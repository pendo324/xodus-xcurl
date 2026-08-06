/* XCurl.dll shim: a real libcurl, adapted to what GDK titles expect of XCurl.
 *
 * GDK's XCurl exports a subset of libcurl's C API, so a stock libcurl can stand
 * in for it. Three things still have to be adapted, and each is here because it
 * cannot be expressed as a curl option the game would set for itself:
 *
 *   1. CA bundle. The game's libHttpClient never sets CURLOPT_CAINFO, and a
 *      libcurl built for Windows has no app-directory default to fall back on
 *      (CURL_CA_BUNDLE is read by the curl *tool*, not the library). TLS verify
 *      is enforced in-game, so without this every HTTPS call fails. Resolved at
 *      runtime from this DLL's own directory, which a compiled-in default could
 *      not do - the title directory differs per install.
 *
 *   2. Connection reuse. libcurl caches connections on the multi handle, and
 *      libHttpClient calls curl_multi_init once per request - measured at 114
 *      multis for 114 transfers - so every call started with an empty cache and
 *      rebuilt TCP+TLS to a host it had just been talking to (median 209ms).
 *      A share handle is the only cache that outlives a multi. With it, the
 *      title's achievement paging went from 609ms to 302ms per page.
 *
 *   3. A Minecraft URL bug. It builds People Hub URLs with an empty owner -
 *      /users/xuid()/people/... - which peoplehub rejects with HTTP 400 "Owner
 *      XUID is required", leaving the in-game Friends list empty.
 *
 * Everything else is forwarded to the real libcurl (shipped alongside as
 * xcurl_real.dll) by PE export forwarders generated into the .def at build
 * time, so the export surface is libcurl's entire API rather than the handful
 * of symbols today's libHttpClient happens to call. Only the five functions
 * below are interposed; adding a sixth means adding it to the intercept list in
 * scripts/gen-def.sh so the generator stops forwarding it.
 *
 * This file is compiled against the pinned libcurl's own headers. That is not a
 * detail: an earlier version declared the API by hand and got CURLSHOPT_LOCKFUNC
 * wrong by one, which silently registered the unlock callback as the lock
 * callback and crashed libcurl on a null dereference inside the connection pool.
 * Real headers turn that class of mistake into a compile error.
 */
/* CURL_EXTERN would otherwise be __declspec(dllimport) - correct for a caller,
 * wrong for us: we *define* five of these names, and a definition contradicting
 * an earlier dllimport declaration is at best a warning and at worst a call
 * routed through an import thunk to ourselves. CURL_STATICLIB makes CURL_EXTERN
 * empty, i.e. plain declarations, which is what a definition needs. The exports
 * come from the generated .def, not from any attribute here. */
#define CURL_STATICLIB 1
/* curl_easy_setopt is a *macro* under GCC (typecheck-gcc.h) that wraps the call
 * in a statement expression to type-check the option's argument. That is fine
 * for a caller and impossible for a definition - the macro expands over our
 * function header. This shim forwards options opaquely anyway, so there is no
 * argument for it to check. */
#define CURL_DISABLE_TYPECHECK 1

#include <windows.h>
#include <curl/curl.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>

static CRITICAL_SECTION g_cs;
static int  g_cs_ready = 0;
static HMODULE g_real = NULL;
static char g_ca[1024];
static char g_logpath[1024];
static int  g_log = 0;          /* enabled when XCURL_LOG=1 in the env */

static void xlog(const char* fmt, ...){
    if (!g_log || !g_logpath[0]) return;
    FILE* f = fopen(g_logpath, "a");
    if (!f) return;
    va_list ap; va_start(ap, fmt); vfprintf(f, fmt, ap); va_end(ap);
    fclose(f);
}

/* Resolved from xcurl_real.dll. Only what the interposed functions need to call
 * through to or use internally - everything else reaches libcurl as a forwarder
 * without passing through this DLL's code at all. */
static CURL*  (*r_easy_init)(void);
static void   (*r_easy_cleanup)(CURL*);
static CURLcode (*r_easy_setopt)(CURL*, CURLoption, ...);
static CURLcode (*r_easy_getinfo)(CURL*, CURLINFO, ...);
static CURLM* (*r_multi_init)(void);
static CURLMsg* (*r_multi_info_read)(CURLM*, int*);
static CURLSH* (*r_share_init)(void);
static CURLSHcode (*r_share_setopt)(CURLSH*, CURLSHoption, ...);

/* The connection pool shared by every easy handle this shim hands out - see (2)
 * in the file header for why it cannot live on the multi handle.
 *
 * DNS, TLS sessions and connections are shared; cookies deliberately are not.
 * Cookie state is per-handle semantics the game may rely on, and sharing it
 * would leak a session cookie between unrelated endpoints: a correctness risk
 * taken for no latency gain, since cookies are not what costs 209ms. */
static CURLSH* g_share = NULL;
static HANDLE g_share_lk[CURL_LOCK_DATA_LAST];

/* libcurl requires these whenever a share is used from more than one thread,
 * and libHttpClient's transfers run on the task queue's thread pool.
 *
 * Semaphores rather than critical sections: a CRITICAL_SECTION has thread
 * affinity, and nothing guarantees libcurl releases a share lock on the thread
 * that took it. A semaphore has no owner, so it cannot raise a spurious
 * "not acquired" error on a legitimate hand-off. Capped at 1, so a release with
 * nothing held fails harmlessly instead of admitting a second thread.
 *
 * One lock per data type rather than one global lock: a single lock would
 * serialize DNS lookups behind connection-cache operations for no reason. They
 * must also be locks of their own and never `g_cs`, which the body-capture path
 * already holds across calls into real libcurl - reusing it would invite a
 * lock-order inversion between a thread taking g_cs then a share lock and a
 * thread doing the reverse. */
static void share_lock(CURL* h, curl_lock_data data, curl_lock_access access, void* ud){
    (void)h;(void)access;(void)ud;
    if (data > 0 && data < CURL_LOCK_DATA_LAST && g_share_lk[data])
        WaitForSingleObject(g_share_lk[data], INFINITE);
}
static void share_unlock(CURL* h, curl_lock_data data, void* ud){
    (void)h;(void)ud;
    if (data > 0 && data < CURL_LOCK_DATA_LAST && g_share_lk[data])
        ReleaseSemaphore(g_share_lk[data], 1, NULL);
}

static void init_once(void){
    if (g_real) return;
    if (!g_cs_ready) return;            /* DllMain not run yet (shouldn't happen) */
    EnterCriticalSection(&g_cs);
    if (!g_real){
        char dir[1024]; HMODULE self=NULL;
        /* FROM_ADDRESS|UNCHANGED_REFCOUNT - resolve this DLL's own path */
        GetModuleHandleExA(0x4|0x2,(LPCSTR)&init_once,&self);
        dir[0]=0;
        if (self) GetModuleFileNameA(self, dir, sizeof dir);
        char* s=strrchr(dir,'\\');
        if (s){
            size_t n=(size_t)(s-dir)+1;
            memcpy(g_ca,dir,n); strcpy(g_ca+n,"cacert.pem");
            memcpy(g_logpath,dir,n); strcpy(g_logpath+n,"xcurl.log");
            char rp[1024]; memcpy(rp,dir,n); strcpy(rp+n,"xcurl_real.dll");
            g_real=LoadLibraryA(rp);
        }
        if (!g_real) { g_ca[0]=0; strcpy(g_ca,"cacert.pem"); g_real=LoadLibraryA("xcurl_real.dll"); }
        { char v[8]={0}; if (GetEnvironmentVariableA("XCURL_LOG",v,sizeof v) && v[0]=='1') g_log=1; }
        xlog("=== xcurl shim init: real=%p ca=%s ===\n", (void*)g_real, g_ca);
        if (g_real){
            HMODULE r=g_real;
            r_easy_init      =(void*)GetProcAddress(r,"curl_easy_init");
            r_easy_cleanup   =(void*)GetProcAddress(r,"curl_easy_cleanup");
            r_easy_setopt    =(void*)GetProcAddress(r,"curl_easy_setopt");
            r_easy_getinfo   =(void*)GetProcAddress(r,"curl_easy_getinfo");
            r_multi_init     =(void*)GetProcAddress(r,"curl_multi_init");
            r_multi_info_read=(void*)GetProcAddress(r,"curl_multi_info_read");
            r_share_init     =(void*)GetProcAddress(r,"curl_share_init");
            r_share_setopt   =(void*)GetProcAddress(r,"curl_share_setopt");

            /* Escape hatch: XCURL_NO_SHARE=1 restores connection-per-request
             * behavior without a rebuild, so a regression in the pool can be
             * isolated in a single launch. */
            char ns[8]={0};
            int no_share = GetEnvironmentVariableA("XCURL_NO_SHARE",ns,sizeof ns) && ns[0]=='1';
            if (!no_share && r_share_init && r_share_setopt){
                int i;
                for (i=0;i<CURL_LOCK_DATA_LAST;i++)
                    g_share_lk[i] = CreateSemaphoreA(NULL, 1, 1, NULL);
                g_share = r_share_init();
                if (g_share){
                    r_share_setopt(g_share, CURLSHOPT_LOCKFUNC,   share_lock);
                    r_share_setopt(g_share, CURLSHOPT_UNLOCKFUNC, share_unlock);
                    r_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT);
                    r_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_SSL_SESSION);
                    r_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_DNS);
                }
            }
            xlog("share=%p (no_share=%d)\n", (void*)g_share, no_share);
        }
    }
    LeaveCriticalSection(&g_cs);
}

/* per-handle slot: URL label + (diagnostic) response-body capture state */
#define XMAP_N    256
#define XBODY_CAP 7168
struct hslot {
    CURL*  h;
    char   url[256];
    int    watch;       /* URL is an in-game social endpoint -> capture body */
    curl_write_callback real_wf;  /* game's real write callback (NULL until set) */
    void*  real_wd;     /* game's real write userdata */
    int    wrapped;     /* our trampoline is installed as this handle's WRITEFUNCTION */
    int    blen;        /* bytes captured into body[] */
    char   body[XBODY_CAP];
};
static struct hslot g_slot[XMAP_N];

static struct hslot* slot_find(CURL* h, int create){
    int i, free_i=-1;
    for(i=0;i<XMAP_N;i++){ if(g_slot[i].h==h) return &g_slot[i]; if(free_i<0&&!g_slot[i].h)free_i=i; }
    if(create && free_i>=0){ memset(&g_slot[free_i],0,sizeof g_slot[free_i]); g_slot[free_i].h=h; return &g_slot[free_i]; }
    return NULL;
}
static void slot_del(CURL* h){
    int i; if(!g_cs_ready) return;
    EnterCriticalSection(&g_cs);
    for(i=0;i<XMAP_N;i++) if(g_slot[i].h==h){ memset(&g_slot[i],0,sizeof g_slot[i]); break; }
    LeaveCriticalSection(&g_cs);
}

/* The in-game social/profile surfaces whose responses we want to see. Anything
 * NOT on this list is never touched by the body-capture wrap. */
static int url_watched(const char* u){
    return u && ( strstr(u,"peoplehub.xboxlive")  || strstr(u,"social.xboxlive")
               || strstr(u,"profile.xboxlive")    || strstr(u,"persona")
               || strstr(u,"realms.minecraft")    || strstr(u,"clubhub")
               || strstr(u,"clubaccounts")        || strstr(u,"userpresence") );
}

/* one-line body dump (newlines/CRs flattened so the log stays grep-able) */
static void xlog_body(struct hslot* s){
    int i; char* p;
    if(!g_log || !s || s->blen<=0) return;
    for(p=s->body,i=0;i<s->blen;i++,p++) if(*p=='\n'||*p=='\r'||*p=='\t') *p=' ';
    xlog("BODY[%d%s] %s | %s\n", s->blen, (s->blen>=XBODY_CAP-1)?"+":"", s->url, s->body);
}

/* our WRITEFUNCTION trampoline: copy (capped) into the slot for logging, then
 * forward verbatim to the game's real callback and return ITS value */
static size_t write_tramp(char* ptr, size_t sz, size_t nm, void* ud){
    struct hslot* s = (struct hslot*)ud;
    size_t n = sz*nm;
    if(s){
        if(s->watch && s->blen < XBODY_CAP-1){
            int room = XBODY_CAP-1 - s->blen;
            int cp = (n < (size_t)room) ? (int)n : room;
            memcpy(s->body + s->blen, ptr, cp);
            s->blen += cp; s->body[s->blen]=0;
        }
        if(s->real_wf) return s->real_wf(ptr,sz,nm,s->real_wd);
    }
    return n;   /* no real callback known: pretend fully consumed */
}

/* ---- interposed exports (everything else is a forwarder from the .def) ---- */

CURL* curl_easy_init(void){
    init_once();
    if(!r_easy_init) return NULL;
    CURL* h=r_easy_init();
    if(h && r_easy_setopt && g_ca[0]) r_easy_setopt(h, CURLOPT_CAINFO, g_ca);
    if(h && r_easy_setopt && g_share) r_easy_setopt(h, CURLOPT_SHARE, g_share);
    return h;
}

void curl_easy_cleanup(CURL* h){
    init_once(); slot_del(h);
    if(r_easy_cleanup) r_easy_cleanup(h);
}

/* Variadic to match libcurl's own declaration. Every curl option takes exactly
 * one argument of pointer size on x86_64 (long, pointer, curl_off_t or function
 * pointer, never a float), so pulling one `void*` out and passing it on is a
 * faithful forward for the whole option space. */
CURLcode curl_easy_setopt(CURL* h, CURLoption o, ...){
    va_list ap; void* v;
    init_once();
    va_start(ap, o); v = va_arg(ap, void*); va_end(ap);

    if(o==CURLOPT_URL && v){
        const char* url=(const char*)v;
        /* Rewrite Minecraft's empty People Hub owner - see (3) in the header.
         * The rewritten URL must outlive this call: libcurl keeps the
         * CURLOPT_URL pointer, so a stack/transient copy dangles and faults in
         * perform. Allocate it and leak it - tiny, and only on Friends calls. */
        const char* eff=url;
        const char* bad=strstr(url,"/users/xuid()/");
        char* fixed=NULL;
        if(bad){
            size_t pre=(size_t)(bad-url);
            const char* rest=bad+14;              /* strlen("/users/xuid()/") */
            size_t need=pre+10+strlen(rest)+1;    /* 10 = strlen("/users/me/") */
            fixed=(char*)malloc(need);
            if(fixed){
                memcpy(fixed,url,pre);
                memcpy(fixed+pre,"/users/me/",10);
                strcpy(fixed+pre+10,rest);
                eff=fixed;
                xlog("rewrote empty xuid() -> me: %s\n", fixed);
            }
        }
        if(g_log){
            EnterCriticalSection(&g_cs);
            struct hslot* s=slot_find(h,1);
            if(s){
                strncpy(s->url,eff,255); s->url[255]=0;
                s->blen=0; s->body[0]=0;
                s->watch=url_watched(eff);
                /* if WRITEFUNCTION was already set on this handle and the URL is
                 * now a watched one, install the trampoline retroactively */
                if(s->watch && s->real_wf && !s->wrapped && r_easy_setopt){
                    r_easy_setopt(h,CURLOPT_WRITEFUNCTION,write_tramp);
                    r_easy_setopt(h,CURLOPT_WRITEDATA,s);
                    s->wrapped=1;
                }
                /* reused handle now points at a NON-watched URL but still carries
                 * our trampoline from a prior request: restore the real callback
                 * so we never feed the game's writer our slot as its userdata */
                else if(!s->watch && s->wrapped && r_easy_setopt){
                    r_easy_setopt(h,CURLOPT_WRITEFUNCTION,s->real_wf);
                    r_easy_setopt(h,CURLOPT_WRITEDATA,s->real_wd);
                    s->wrapped=0;
                }
            }
            LeaveCriticalSection(&g_cs);
        }
        return r_easy_setopt?r_easy_setopt(h,o,eff):CURLE_FAILED_INIT;
    }
    /* Body-capture wrap - ONLY active under XCURL_LOG and ONLY for watched URLs.
     * Everything else falls through to the real libcurl untouched. */
    if(g_log && o==CURLOPT_WRITEFUNCTION){
        EnterCriticalSection(&g_cs);
        struct hslot* s=slot_find(h,1);
        if(s){
            s->real_wf=(curl_write_callback)v;
            if(s->watch && v && r_easy_setopt){
                CURLcode rc=r_easy_setopt(h,CURLOPT_WRITEFUNCTION,write_tramp);
                r_easy_setopt(h,CURLOPT_WRITEDATA,s);   /* re-assert our userdata */
                s->wrapped=1;
                LeaveCriticalSection(&g_cs);
                return rc;
            }
            s->wrapped=0;   /* not wrapping this handle: real WRITEFUNCTION below */
        }
        LeaveCriticalSection(&g_cs);
        return r_easy_setopt?r_easy_setopt(h,o,v):CURLE_FAILED_INIT;
    }
    if(g_log && o==CURLOPT_WRITEDATA){
        EnterCriticalSection(&g_cs);
        struct hslot* s=slot_find(h,1);
        if(s){
            s->real_wd=v;
            if(s->wrapped && r_easy_setopt){
                r_easy_setopt(h,CURLOPT_WRITEDATA,s);   /* keep slot as userdata */
                LeaveCriticalSection(&g_cs);
                return CURLE_OK;
            }
        }
        LeaveCriticalSection(&g_cs);
        return r_easy_setopt?r_easy_setopt(h,o,v):CURLE_FAILED_INIT;
    }
    return r_easy_setopt?r_easy_setopt(h,o,v):CURLE_FAILED_INIT;
}

/* Interposed for the multi-handle census only: it is how we know libHttpClient
 * allocates one cache per request, which is the entire reason g_share exists. */
CURLM* curl_multi_init(void){
    init_once();
    CURLM* m = r_multi_init?r_multi_init():NULL;
    if(g_log){
        static long n_multi = 0;
        xlog("MULTI_INIT #%ld m=%p\n", ++n_multi, m);
    }
    return m;
}

/* Interposed to log completions. NUM_CONNECTS is the direct answer to "did this
 * transfer reuse a connection": 0 means it came out of the pool, and a reused
 * connection also reports appconnect=0 because no handshake happened. */
CURLMsg* curl_multi_info_read(CURLM* m, int* q){
    init_once();
    CURLMsg* msg = r_multi_info_read ? r_multi_info_read(m,q) : NULL;
    if(g_log && msg && msg->msg==CURLMSG_DONE && msg->easy_handle){
        CURL* e = msg->easy_handle;
        long code=0, nconn=-1;
        curl_off_t t_total=0, t_conn=0, t_app=0;
        if(r_easy_getinfo){
            r_easy_getinfo(e, CURLINFO_RESPONSE_CODE, &code);
            r_easy_getinfo(e, CURLINFO_NUM_CONNECTS, &nconn);
            r_easy_getinfo(e, CURLINFO_TOTAL_TIME_T, &t_total);
            r_easy_getinfo(e, CURLINFO_CONNECT_TIME_T, &t_conn);
            r_easy_getinfo(e, CURLINFO_APPCONNECT_TIME_T, &t_app);
        }
        EnterCriticalSection(&g_cs);
        struct hslot* s=slot_find(e,0);
        xlog("DONE rc=%d http=%ld newconn=%ld total=%.0fms tcp=%.0fms tls=%.0fms url=%s\n",
             (int)msg->data.result, code, nconn,
             t_total/1000.0, t_conn/1000.0, t_app/1000.0, s?s->url:"?");
        if(s && s->watch){ xlog_body(s); s->blen=0; s->body[0]=0; }
        LeaveCriticalSection(&g_cs);
    }
    return msg;
}

BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID v){
    (void)h;(void)v;
    if(reason==DLL_PROCESS_ATTACH){ InitializeCriticalSection(&g_cs); g_cs_ready=1; }
    return TRUE;
}
