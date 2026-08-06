# xodus-xcurl

A drop-in replacement for the GDK's `XCurl.dll`, built from a SHA-pinned stock
libcurl plus a thin shim that adapts it to what GDK titles expect.

GDK titles reach the network through `XCurl.dll`, which exports a subset of
libcurl's C API. A stock libcurl can stand in for it — but not unmodified, for
three reasons that cannot be expressed as options the game would set for itself.

## What the shim changes

**CA bundle.** libHttpClient never sets `CURLOPT_CAINFO`, and a libcurl built for
Windows has no application-directory default to fall back on (`CURL_CA_BUNDLE`
is read by the curl *tool*, not the library). TLS verification is enforced
in-game, so without this every HTTPS call fails. The shim resolves `cacert.pem`
from its own DLL directory at runtime — a compiled-in path could not, since the
title directory differs per install.

**Connection reuse.** libcurl caches connections on the *multi* handle, and
libHttpClient calls `curl_multi_init` once per request — measured at 114 multis
for 114 transfers. Every call therefore started with an empty cache and rebuilt
TCP+TLS to a host it had just been talking to. A `CURLSH` share handle is the
only cache that outlives a multi, so the shim creates one and attaches it to
every easy handle:

| | connection reuse | median transfer | median TLS handshake | achievement page |
|---|---:|---:|---:|---:|
| without share | 1% | 512 ms | 209 ms | 609 ms |
| with share | 30% | 310 ms | 158 ms | 302 ms |

DNS, TLS sessions and connections are shared; cookies deliberately are not —
sharing cookie state would leak a session cookie between unrelated endpoints for
no latency gain. The 30% figure is dominated by hosts contacted once per session,
where there is no prior connection to reuse; on a host the title actually talks
to repeatedly (`achievements.xboxlive.com`) reuse is 78%.

Set `XCURL_NO_SHARE=1` to disable the share handle without rebuilding, so a
suspected regression can be isolated in one launch.

**A Minecraft URL bug.** Minecraft builds People Hub URLs with an empty owner —
`/users/xuid()/people/...` — which peoplehub rejects with HTTP 400 "Owner XUID is
required", leaving the in-game Friends list empty. The shim rewrites it to
`/users/me/`.

Everything else is a PE export forwarder to the real libcurl, so calls that need
no adaptation never enter this DLL's code.

## Why a shim and not a patched libcurl

The runtime DLLs are stock msys2 packages pinned by filename and SHA-256 in
[`third_party/xcurl-msys2.lock`](third_party/xcurl-msys2.lock). Anyone can re-run
the build and get the same bytes without trusting a binary we hand them. Building
libcurl from source would trade that away for a perpetual rebase of the
OpenSSL/nghttp2/ngtcp2/libpsl/libssh2/zstd/zlib closure — and the Minecraft URL
rewrite would still need a shim regardless, since it is a title bug rather than a
libcurl one.

## Build

```sh
scripts/build.sh [OUT_DIR] [WORKDIR]     # default build/set, build/work
scripts/install.sh TITLE_DIR [SET_DIR]
```

Needs `mingw-w64` (`x86_64-w64-mingw32-gcc`), `curl`, `tar`, `zstd`, `sha256sum`.

The build is byte-reproducible: a fixed package set and a timestamp-free,
fixed-image-base link. `install.sh` preserves anything the title shipped as
`*.xodus-orig`, so it is reversible:

```sh
for f in TITLE_DIR/*.xodus-orig; do mv "$f" "${f%.xodus-orig}"; done
```

## How it is put together

`scripts/gen-def.sh` reads the real libcurl's export table and generates a `.def`
in which the five interposed functions export normally and every other symbol
becomes a forwarder (`curl_easy_perform = xcurl_real.curl_easy_perform`). This
matters more than it sounds: the previous hand-written version had trampolines
for exactly the 17 symbols the current libHttpClient happens to call, and XCurl
is loaded dynamically, so any other symbol — a different GDK version, a different
title — would have resolved to `NULL` through `GetProcAddress` with no diagnostic
at all. Deriving the list from the DLL means the export surface is libcurl's
whole API by construction. `build.sh` asserts the two tables match exactly.

The shim is compiled against the `curl.h` from the *same pinned package*, so its
view of the ABI cannot drift from the libcurl it forwards to. That is not
cosmetic: an earlier version declared the API by hand and had `CURLSHOPT_LOCKFUNC`
off by one, which silently registered the unlock callback as the lock callback —
every lock performed a release, nothing ever locked, and libcurl crashed on a
null dereference inside the connection pool. With real headers that is a compile
error.

## Diagnostics

`XCURL_LOG=1` writes `xcurl.log` beside the DLL: one line per completed transfer
with the HTTP status, whether a new connection had to be created
(`newconn=0` means the pool was used), and the TCP/TLS/total timings. It also
captures response bodies for Xbox Live social and profile endpoints, which is how
the People Hub bug above was found. It is off by default — those bodies contain
account data.

## Layout

```
src/xcurl-shim.c            the shim; five interposed functions
scripts/fetch-msys2.sh      download + SHA-verify + extract the pinned closure
scripts/gen-def.sh          generate the forwarding .def from the real DLL
scripts/build.sh            orchestrate + verify
scripts/install.sh          install beside a title, reversibly
third_party/xcurl-msys2.lock  the pinned package set
```
