#!/usr/bin/env bash
# Build the XCurl replacement set: a patched XCurl.dll plus the libcurl runtime
# closure it forwards to, ready to drop beside a GDK title.
#
#   scripts/build.sh [OUT_DIR] [WORKDIR]
#     OUT_DIR   where the finished set lands (default: build/set)
#     WORKDIR   download/extract cache (default: build/work), safe to keep
#               across builds - packages are re-verified by SHA either way.
#
# The result is byte-reproducible: a fixed package set (third_party/xcurl-msys2.lock)
# and a timestamp-free, fixed-image-base link of the one DLL we compile.
set -Eeuo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$SRC/build/set}"
WORK="${2:-$SRC/build/work}"
CC="${CC:-x86_64-w64-mingw32-gcc}"
OBJDUMP="${OBJDUMP:-${CC%-gcc}-objdump}"

for t in "$CC" "$OBJDUMP"; do
  command -v "$t" >/dev/null || { echo "!! need $t (install mingw-w64)" >&2; exit 1; }
done
mkdir -p "$OUT" "$WORK"

"$SRC/scripts/fetch-msys2.sh" "$WORK"
ROOT="$WORK/root/mingw64"

echo "== Assembling the runtime closure"
# Everything libcurl needs at runtime ships beside the game; the loader has no
# msys2 prefix to search.
find "$ROOT/bin" -maxdepth 1 -name '*.dll' -exec cp -t "$OUT" {} +
# libcurl itself is renamed, because the shim takes its place under the name the
# game loads (XCurl.dll) and forwards here.
mv "$OUT/libcurl-4.dll" "$OUT/xcurl_real.dll"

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

echo "== Generating the forwarding .def"
"$SRC/scripts/gen-def.sh" "$OUT/xcurl_real.dll" "$WORK/xcurl.def" xcurl_real

echo "== Building the shim"
# Compiled against the *same pinned package's* curl.h, so the shim's view of the
# ABI cannot drift from the libcurl it forwards to. The previous hand-declared
# version got CURLSHOPT_LOCKFUNC wrong by one and crashed libcurl inside the
# connection pool; with real headers that is a compile error.
#
# Determinism: -s strips symbols, --no-insert-timestamp zeroes the PE timestamp,
# --image-base pins the base mingw otherwise randomizes per link (runtime ASLR
# is preserved via .reloc).
# shellcheck disable=SC2054  # commas are intentional -Wl argument separators
DET=(-s -Wl,--no-insert-timestamp -Wl,--image-base,0x180000000)
"$CC" -O2 -Wall -Wextra -shared "${DET[@]}" \
  -I"$ROOT/include" \
  -o "$OUT/XCurl.dll" "$SRC/src/xcurl-shim.c" "$WORK/xcurl.def"

echo "== Verifying"
# The forwarders are the whole design, so assert they actually got emitted
# rather than trusting the linker accepted the .def. A .def whose EXPORTS were
# quietly ignored would still link and would still load - and every non-
# interposed curl call would resolve to nothing at runtime.
fwd="$("$OBJDUMP" -p "$OUT/XCurl.dll" | grep -c 'Forwarder RVA' || true)"
[ "$fwd" -gt 50 ] ||
  { echo "!! only $fwd export forwarders in XCurl.dll; the .def did not take" >&2; exit 1; }
# The shim must not forward the functions it exists to interpose.
for f in curl_easy_init curl_easy_setopt curl_multi_init; do
  "$OBJDUMP" -p "$OUT/XCurl.dll" | grep -q "Forwarder RVA -- xcurl_real\.$f\$" &&
    { echo "!! $f is forwarded, not interposed" >&2; exit 1; }
done
# XCurl is loaded by GetProcAddress, so a symbol the game wants but we lack is a
# silent NULL rather than a load failure. Compare the two tables directly.
#
# Read names only from the [Ordinal/Name Pointer] table. The Export Address
# Table lists an entry per export too, but its last field is the RVA - or, for a
# forwarder, the target - so scraping both tables would double the count and let
# a name go missing behind a matching stray token.
exports() {
  "$OBJDUMP" -p "$1" \
    | awk '/\[Ordinal\/Name Pointer\] Table/{g=1;next} g&&/^$/{g=0} g&&/\+base\[/{print $NF}' \
    | sort -u
}
exp_real="$(exports "$OUT/xcurl_real.dll")"
exp_shim="$(exports "$OUT/XCurl.dll")"
missing="$(comm -23 <(echo "$exp_real") <(echo "$exp_shim"))"
[ -z "$missing" ] ||
  { echo "!! XCurl.dll is missing exports the real libcurl has:" >&2
    echo "$missing" >&2; exit 1; }
echo "   $(wc -l <<<"$exp_shim") exports, $fwd forwarded (ok)"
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
