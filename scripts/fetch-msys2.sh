#!/usr/bin/env bash
# Download, verify and extract the msys2 mingw64 libcurl closure into
# WORKDIR/root, from the exact package set pinned in third_party/xcurl-msys2.lock.
#
# The lock is what keeps the shipped XCurl auditable: every input is a stock
# msys2 package identified by filename + SHA-256, so a third party can re-run
# this and get the same bytes without trusting anything we hand them. We link
# libcurl's *static* archives out of these packages, so the shipped DLL is not
# itself a stock artifact - but it is reproducible from stock ones. A from-source
# libcurl build would give that up too and add a perpetual rebase of the
# OpenSSL/nghttp2/ngtcp2/libpsl/libssh2/zstd/zlib closure, which is why this
# project patches libcurl's *behavior* from the outside (see src/xcurl-shim.c)
# rather than its source.
#
# Regenerate the lock by deleting it and re-running, e.g. when a pinned package
# rotates off the mirror. Review the diff before committing: a changed closure
# is a changed supply chain.
#
# Usage: scripts/fetch-msys2.sh WORKDIR
set -Eeuo pipefail

WORK="${1:?usage: fetch-msys2.sh WORKDIR}"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MSYS2_REPO="${MSYS2_REPO:-https://repo.msys2.org/mingw/mingw64}"
# curl brings the headers and the whole static-link closure; crt-git supplies the
# msys2 CRT those archives were compiled against (see the note in the lock file).
ROOT_PKGS=(mingw-w64-x86_64-curl mingw-w64-x86_64-crt-git)
LOCK="${XCURL_LOCK:-$SRC/third_party/xcurl-msys2.lock}"

for t in curl tar zstd sha256sum awk; do
  command -v "$t" >/dev/null || { echo "!! need $t" >&2; exit 1; }
done

CURL=(curl -fsSL --retry 5 --retry-connrefused --retry-delay 3 --connect-timeout 30)
mkdir -p "$WORK/pkgs" "$WORK/root"

declare -A PKG_FILE PKG_SHA
order=()

if [ -f "$LOCK" ]; then
  echo "== Using pinned package lock: $LOCK"
  while read -r pkg file sha; do
    [ -n "$pkg" ] || continue
    order+=("$pkg"); PKG_FILE["$pkg"]="$file"; PKG_SHA["$pkg"]="$sha"
  done < <(grep -vE '^\s*(#|$)' "$LOCK")
  echo "   ${#order[@]} pinned packages"
else
  echo "== No lock; resolving the current msys2 closure of ${ROOT_PKGS[*]}"
  "${CURL[@]}" "$MSYS2_REPO/mingw64.db" -o "$WORK/mingw64.db"
  mkdir -p "$WORK/db"; tar -C "$WORK/db" -xf "$WORK/mingw64.db"

  # %DEPENDS%/%PROVIDES% may carry >=version constraints; strip them.
  parse_field() {
    awk -v f="%$1%" '$0==f{g=1;next} /^%/{g=0} g&&NF{sub(/[<>=].*/,"");print}' "$2"
  }
  declare -A PKG_DESC PROVIDES
  for d in "$WORK"/db/*/; do
    desc="$d/desc"; [ -f "$desc" ] || continue
    name="$(awk '/^%NAME%/{getline;print;exit}' "$desc")"
    file="$(awk '/^%FILENAME%/{getline;print;exit}' "$desc")"
    sha="$(awk '/^%SHA256SUM%/{getline;print;exit}' "$desc")"
    if [ -n "$name" ]; then
      PKG_FILE["$name"]="$file"; PKG_SHA["$name"]="$sha"; PKG_DESC["$name"]="$desc"
    fi
    while IFS= read -r p; do [ -n "$p" ] && PROVIDES["$p"]="$name"; done \
      < <(parse_field PROVIDES "$desc")
  done
  resolve() {  # map a dependency token to a concrete package name
    local tok="$1"
    [ -n "${PKG_FILE[$tok]:-}" ] && { echo "$tok"; return; }
    [ -n "${PROVIDES[$tok]:-}" ] && { echo "${PROVIDES[$tok]}"; return; }
    return 1
  }
  declare -A SEEN; queue=("${ROOT_PKGS[@]}")
  while ((${#queue[@]})); do
    pkg="${queue[0]}"; queue=("${queue[@]:1}")
    [ -n "${SEEN[$pkg]:-}" ] && continue
    SEEN["$pkg"]=1; order+=("$pkg")
    desc="${PKG_DESC[$pkg]:-}"
    [ -n "$desc" ] && [ -f "$desc" ] || { echo "!! no desc for $pkg" >&2; exit 1; }
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue
      if r="$(resolve "$dep")"; then
        queue+=("$r")
      else
        # Fail closed: a dropped dependency would silently produce an incomplete
        # closure, and the symptom would be a missing DLL at game launch rather
        # than an error here.
        echo "!! unresolved dependency '$dep' of '$pkg'; closure would be incomplete" >&2
        exit 1
      fi
    done < <(parse_field DEPENDS "$desc")
  done
  echo "   resolved ${#order[@]} packages; writing $LOCK"
  {
    echo "# msys2 mingw64 closure of ${ROOT_PKGS[*]} (name filename sha256)."
    echo "# Regenerate: delete this file and re-run scripts/fetch-msys2.sh."
    for pkg in "${order[@]}"; do
      printf '%s %s %s\n' "$pkg" "${PKG_FILE[$pkg]}" "${PKG_SHA[$pkg]}"
    done
  } > "$LOCK"
fi

echo "== Downloading + verifying + extracting"
for pkg in "${order[@]}"; do
  file="${PKG_FILE[$pkg]}"; sha="${PKG_SHA[$pkg]}"
  [ -n "$file" ] && [ -n "$sha" ] || { echo "!! missing file/sha for $pkg" >&2; exit 1; }
  out="$WORK/pkgs/$file"
  [ -f "$out" ] || "${CURL[@]}" "$MSYS2_REPO/$file" -o "$out"
  got="$(sha256sum "$out" | cut -d' ' -f1)"
  [ "$got" = "$sha" ] || { echo "!! SHA mismatch for $file (want $sha, got $got)" >&2; exit 1; }
  tar -C "$WORK/root" -xf "$out" 2>/dev/null || \
    tar -C "$WORK/root" --use-compress-program=unzstd -xf "$out"
done

# The headers matter as much as the archives: the shim is compiled against the
# curl.h from this same pinned package, so its view of the ABI cannot drift from
# the libcurl it is linked against.
[ -f "$WORK/root/mingw64/include/curl/curl.h" ] ||
  { echo "!! no curl/curl.h in the extracted closure" >&2; exit 1; }
[ -f "$WORK/root/mingw64/lib/libcurl.a" ] ||
  { echo "!! no libcurl.a in the extracted closure" >&2; exit 1; }
# libcurl-4.dll is not shipped; it is the manifest gen-def.sh reads the export
# surface from, so the .def cannot drift from what a real libcurl exports.
[ -f "$WORK/root/mingw64/bin/libcurl-4.dll" ] ||
  { echo "!! no libcurl-4.dll in the extracted closure" >&2; exit 1; }
# Provided by crt-git; without it the static archives will not link (see lock).
[ -f "$WORK/root/mingw64/lib/libmsvcrt.a" ] ||
  { echo "!! no libmsvcrt.a; the msys2 CRT pin is missing from the lock" >&2; exit 1; }
echo "   ok: $WORK/root/mingw64 (curl.h $(awk -F'"' '/LIBCURL_VERSION /{print $2}' \
  "$WORK/root/mingw64/include/curl/curlver.h"))"
