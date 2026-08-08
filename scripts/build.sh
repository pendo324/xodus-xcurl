#!/usr/bin/env bash
# Build the XCurl replacement set: one self-contained XCurl.dll plus the CA
# trust store it needs, ready to drop beside a GDK title.
#
#   scripts/build.sh [OUT_DIR] [WORKDIR]
#     OUT_DIR   where the finished set lands (default: build/set)
#     WORKDIR   download/extract cache (default: build/work), safe to keep
#               across builds - packages are re-verified by SHA either way.
#
# The result is byte-reproducible: a fixed package set (third_party/xcurl-msys2.lock)
# and a timestamp-free, fixed-image-base link of the one DLL we compile.
#
# libcurl is linked in statically, so the shipped DLL is not itself a stock msys2
# artifact the way a copied libcurl-4.dll would be - it is reproducible from
# stock ones instead. What that buys is a single file with no dependency beyond
# the Windows API: no ~25-DLL runtime closure to install beside the game, and no
# way for another module in the process to shadow one of them.
set -Eeuo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$SRC/build/set}"
WORK="${2:-$SRC/build/work}"
CC="${CC:-x86_64-w64-mingw32-gcc}"
OBJDUMP="${OBJDUMP:-${CC%-gcc}-objdump}"

for t in "$CC" "$OBJDUMP" pkg-config; do
  command -v "$t" >/dev/null || { echo "!! need $t (install mingw-w64)" >&2; exit 1; }
done
mkdir -p "$OUT" "$WORK"

"$SRC/scripts/fetch-msys2.sh" "$WORK"
ROOT="$WORK/root/mingw64"

echo "== Fetching the CA trust store"
# Not taken from the msys2 closure: that package ships ca-bundle.crt as an empty
# placeholder for update-ca-trust to fill in, and its only real bundle is
# p11-kit's unfiltered NSS dump with no purpose attributes. See
# third_party/cacert.lock for the pin and the refresh procedure.
read -r ca_url ca_sha _ < <(grep -vE '^\s*(#|$)' "$SRC/third_party/cacert.lock")
[ -n "$ca_url" ] && [ -n "$ca_sha" ] ||
  { echo "!! third_party/cacert.lock has no pinned bundle" >&2; exit 1; }
ca="$WORK/cacert.pem"
[ -f "$ca" ] || curl -fsSL --retry 5 --retry-delay 3 "$ca_url" -o "$ca"
got="$(sha256sum "$ca" | cut -d' ' -f1)"
[ "$got" = "$ca_sha" ] ||
  { echo "!! CA bundle SHA mismatch (want $ca_sha, got $got)." >&2
    echo "   The store was probably refreshed upstream; review and re-pin" \
         "third_party/cacert.lock rather than deleting the check." >&2; exit 1; }
cp "$ca" "$OUT/cacert.pem"
echo "   $(grep -c 'BEGIN CERTIFICATE' "$OUT/cacert.pem") roots (verified)"

echo "== Generating the .def"
# The stock libcurl-4.dll is read as an export manifest only; it is not shipped.
"$SRC/scripts/gen-def.sh" "$ROOT/bin/libcurl-4.dll" "$WORK/xcurl.def"

echo "== Building the shim"
# Compiled against the *same pinned package's* curl.h, not a hand-declared API,
# so the shim's view of the ABI cannot silently drift from the libcurl it links
# against - a mismatched option or callback signature is a compile error.
#
# The static link line comes from libcurl's own .pc rather than a hand-kept list,
# so a libcurl bump that adds a dependency does not silently drop a feature. Its
# -L paths are absolute to an installed /mingw64, which this closure is not.
#
# -L"$ROOT/lib" precedes everything so the msys2 CRT import libraries win over
# the host toolchain's: these archives were compiled against msys2's headers and
# reference CRT entry points the host mingw-w64 may not provide in the same form
# (see third_party/xcurl-msys2.lock).
export PKG_CONFIG_PATH="$ROOT/lib/pkgconfig" PKG_CONFIG_SYSROOT_DIR=
mapfile -t CURL_LIBS < <(pkg-config --static --libs libcurl \
  | sed "s|/mingw64/lib|$ROOT/lib|g" | tr ' ' '\n' | grep -v '^$')
[ "${#CURL_LIBS[@]}" -gt 5 ] ||
  { echo "!! pkg-config gave no static link line for libcurl" >&2; exit 1; }

# Determinism: -s strips symbols, --no-insert-timestamp zeroes the PE timestamp,
# --image-base pins the base mingw otherwise randomizes per link (runtime ASLR
# is preserved via .reloc).
# shellcheck disable=SC2054  # commas are intentional -Wl argument separators
DET=(-s -Wl,--no-insert-timestamp -Wl,--image-base,0x180000000)
"$CC" -O2 -Wall -Wextra -shared "${DET[@]}" \
  -I"$ROOT/include" \
  -o "$OUT/XCurl.dll" "$SRC/src/xcurl-shim.c" "$WORK/xcurl.def" \
  -L"$ROOT/lib" -Wl,-Bstatic "${CURL_LIBS[@]}" -Wl,-Bdynamic \
  -lws2_32 -lcrypt32 -lbcrypt -liphlpapi -lwldap32 -lsecur32 -ladvapi32 \
  -lgdi32 -luser32

echo "== Verifying"
# Self-containment is the whole point of the static link, so assert it: anything
# outside this allowlist means a dependency leaked back in and would have to be
# installed beside the game.
sysdlls='^(KERNEL32|msvcrt|WS2_32|CRYPT32|bcrypt|ADVAPI32|USER32|GDI32|IPHLPAPI|WLDAP32|Secur32|ntdll|api-ms-)'
extra="$("$OBJDUMP" -p "$OUT/XCurl.dll" | awk '/DLL Name:/{print $3}' \
  | grep -Eiv "$sysdlls" || true)"
[ -z "$extra" ] ||
  { echo "!! XCurl.dll still imports non-system DLLs, so it is not self-contained:" >&2
    echo "$extra" >&2; exit 1; }
# A forwarder here would mean the .def named a second module to resolve the
# symbol from - but nothing else ships beside this DLL, so every such call
# would fail to resolve.
fwd="$("$OBJDUMP" -p "$OUT/XCurl.dll" | grep -c 'Forwarder RVA' || true)"
[ "$fwd" -eq 0 ] ||
  { echo "!! XCurl.dll has $fwd export forwarders; nothing is shipped to forward to" >&2; exit 1; }
# XCurl is loaded by GetProcAddress, so a symbol the game wants but we lack is a
# silent NULL rather than a load failure. Compare the two tables directly.
#
# Read names only from the [Ordinal/Name Pointer] table. The Export Address
# Table lists an entry per export too, but its last field is the RVA - or, for a
# forwarder, the target - so scraping both tables would double the count and let
# a name go missing behind a matching stray token.
#
# Matched on each row's leading "[ N]" rather than a "+base[...]" column, since
# binutils has changed whether that column is printed here across versions -
# see scripts/gen-def.sh, which reads the same table for the same reason.
exports() {
  "$OBJDUMP" -p "$1" \
    | awk '/\[Ordinal\/Name Pointer\] Table/{g=1;next} g&&/^$/{g=0} g&&/^\t\[/{print $NF}' \
    | sort -u
}
exp_real="$(exports "$ROOT/bin/libcurl-4.dll")"
exp_shim="$(exports "$OUT/XCurl.dll")"
missing="$(comm -23 <(echo "$exp_real") <(echo "$exp_shim"))"
[ -z "$missing" ] ||
  { echo "!! XCurl.dll is missing exports the real libcurl has:" >&2
    echo "$missing" >&2; exit 1; }
echo "   $(wc -l <<<"$exp_shim") exports, self-contained, $(stat -c%s "$OUT/XCurl.dll") bytes (ok)"
# The interposed names must resolve to *our* code. If a .def alias were dropped,
# the export would silently bind to the static libcurl's own definition and the
# CA bundle, share handle and URL fix would all quietly stop being applied.
# Their addresses therefore have to differ from the un-interposed ones nearby.
for f in curl_easy_init curl_easy_setopt curl_multi_init curl_multi_info_read; do
  grep -qx "$f = shim_$f" "$WORK/xcurl.def" ||
    { echo "!! $f is not aliased to shim_$f in the .def; it would not be interposed" >&2
      exit 1; }
done
# An empty or truncated trust store fails *open* in the worst way: the game's
# HTTPS calls all fail verification and the title reports a generic sign-in
# error with nothing pointing at the certificate file. This shipped once, as a
# zero-byte cacert.pem copied from the msys2 placeholder.
roots="$(grep -c 'BEGIN CERTIFICATE' "$OUT/cacert.pem" || true)"
[ "$roots" -ge 50 ] ||
  { echo "!! cacert.pem has only $roots roots; the trust store is not usable" >&2; exit 1; }

echo
echo "Set built: $OUT"
echo "Install beside a title with: scripts/install.sh TITLE_DIR [$OUT]"
