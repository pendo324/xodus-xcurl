# xodus-xcurl

A drop-in replacement for the GDK's `XCurl.dll`: one self-contained DLL, built from a SHA-pinned stock `libcurl` plus a thin shim that adapts it to what GDK titles expect. It has no dependency beyond the Windows API, so installing it is two files — `XCurl.dll` and `cacert.pem`.

GDK titles reach the network through `XCurl.dll`, which exports a subset of `libcurl`'s C API. A stock `libcurl` can stand in for it — but not unmodified, for three reasons that cannot be expressed as options the game would set for itself.

> [!CAUTION]
> Unofficial project. Not affiliated with, endorsed by, or sponsored by Microsoft or Xbox.

> [!NOTE]
> **AI disclaimer.** Substantial portions of this repository were written with AI assistance. The measurements quoted below are real, taken from instrumented runs. Review the code on its own merits rather than assuming a human wrote every line.

## What the shim changes

**CA bundle.** `libHttpClient` never sets `CURLOPT_CAINFO`, and a `libcurl` built for Windows has no application-directory default to fall back on (`CURL_CA_BUNDLE` is read by the curl *tool*, not the library). TLS verification is enforced in-game, so without this every HTTPS call fails. The shim resolves `cacert.pem` from its own DLL directory at runtime — a compiled-in path could not, since the title directory differs per install.

**Connection reuse.** `libcurl` caches connections on the *multi* handle, and `libHttpClient` calls `curl_multi_init` once per request — measured at 114 multis for 114 transfers. Every call therefore started with an empty cache and rebuilt TCP+TLS to a host it had just been talking to. A `CURLSH` share handle is the only cache that outlives a multi, so the shim creates one and attaches it to every easy handle:

| | connection reuse | median transfer | median TLS handshake | achievement page |
|---|---:|---:|---:|---:|
| without share | 1% | 512 ms | 209 ms | 609 ms |
| with share | 30% | 310 ms | 158 ms | 302 ms |

DNS, TLS sessions and connections are shared; cookies deliberately are not — sharing cookie state would leak a session cookie between unrelated endpoints for no latency gain. The 30% figure is dominated by hosts contacted once per session, where there is no prior connection to reuse; on a host the title actually talks to repeatedly (`achievements.xboxlive.com`) reuse is 78%.

Set `XCURL_NO_SHARE=1` to disable the share handle without rebuilding, so a suspected regression can be isolated in one launch.

This is experimental: the bundled `libHttpClient` may deliberately avoid reusing connections for a reason that has not surfaced yet. In testing it produces real gains without any noticeable regressions, so it is enabled by default.

**Malformed URLs.** Titles sometimes request a URL with a raw space in it — Minecraft asks for a CDN asset literally named `logomark_48x48 (1).png`, and libcurl's URL parser answers `CURLE_URL_MALFORMAT` before a byte goes out. The name comes from a server-side manifest, so the title cannot spell it differently, and the `XCurl` it was written against clearly accepts it. The shim percent-encodes such a URL back into something legal. Only URLs libcurl would otherwise *reject* are touched — one that parses is forwarded byte-identical, so a pre-signed request URI can never be perturbed.

Everything else is the statically linked `libcurl`'s own code, exported directly. Only the five interposed functions pass through the shim, and only when the *game* calls them — `libcurl`'s internal calls bind at link time and never come back through here.

## Why a shim and not a patched `libcurl`

Every input is a stock msys2 package pinned by filename and SHA-256 in [`third_party/xcurl-msys2.lock`](third_party/xcurl-msys2.lock). Anyone can re-run the build and get the same bytes without trusting a binary we hand them. Building `libcurl` from source would trade that away for a perpetual rebase of the OpenSSL/nghttp2/ngtcp2/libpsl/libssh2/zstd/zlib closure — and it would buy nothing, since every adaptation above is a property of how the *title* uses the API rather than a defect in `libcurl`. A patched `libcurl` would still need the same interposition.

Note what the static link does and does not preserve. The shipped `XCurl.dll` is *not* itself a stock artifact you can checksum against msys2, the way a copied `libcurl-4.dll` would be; it is reproducible **from** stock artifacts instead.

The one build-time wrinkle is that msys2's static archives expect msys2's mingw-w64 CRT (`libcrypto.a` references `__imp__vsnprintf`, which a distro mingw-w64 does not provide), so that CRT is pinned in the same lock file and its `lib` directory goes first on the link line.

## Build

```sh
scripts/build.sh [OUT_DIR] [WORKDIR]     # default build/set, build/work
scripts/install.sh TITLE_DIR [SET_DIR]
```

Needs `mingw-w64` (`x86_64-w64-mingw32-gcc`), `curl`, `tar`, `zstd`, `sha256sum`.

The build is byte-reproducible: a fixed package set and a timestamp-free, fixed-image-base link. `install.sh` preserves anything the title shipped as `*.xodus-orig`, so it is reversible:

```sh
for f in TITLE_DIR/*.xodus-orig; do mv "$f" "${f%.xodus-orig}"; done
```

## How it is put together

`scripts/gen-def.sh` reads a real `libcurl`'s export table — as a manifest only; that DLL is not shipped — and generates a `.def` listing all of it. The five interposed functions are exported under `libcurl`'s name but bound to ours (`curl_easy_init = shim_curl_easy_init`), which is why the shim defines them under a `shim_` prefix: the real symbol has to stay reachable for us to call through to. Every other name is exported straight out of `libcurl.a`. This matters more than it sounds: [BedrockOnLinux's `XCurl.dll`](https://github.com/Wyze3306/BedrockOnLinux) forwards only the symbols its author's `libHttpClient` happened to call, and XCurl is loaded dynamically, so any other symbol — a different GDK version, a different title — resolves to `NULL` through `GetProcAddress` with no diagnostic at all. Deriving the list from the DLL means the export surface is `libcurl`'s whole API by construction. `build.sh` asserts the two tables match exactly.

The shim is compiled against the `curl.h` from the *same pinned package*, so its view of the ABI cannot drift from the `libcurl` it links against — a hand-declared API risks the two silently disagreeing on option or callback signatures, a class of bug that real headers turn into a compile error.

## Diagnostics

`XCURL_LOG=1` writes `xcurl.log` beside the DLL: one line per completed transfer with the HTTP status, whether a new connection had to be created (`newconn=0` means the pool was used), and the TCP/TLS/total timings. It also captures response bodies for Xbox Live social and profile endpoints, which is how the presence and malformed-URL problems above were found. It is off by default — those bodies contain account data.

## Layout

```
src/xcurl-shim.c              the shim; five interposed functions
scripts/fetch-msys2.sh        download + SHA-verify + extract the pinned closure
scripts/gen-def.sh            generate the .def from a real libcurl's exports
scripts/build.sh              orchestrate + verify (incl. that nothing leaked in)
scripts/install.sh            install beside a title, reversibly
third_party/xcurl-msys2.lock  the pinned package set
third_party/cacert.lock       the pinned CA trust store
```
