#!/usr/bin/env bash
# Install a built set beside a GDK title.
#
#   scripts/install.sh TITLE_DIR [SET_DIR]
#
# The title loads its HTTP stack by name, so the shim is installed *as* XCurl.dll
# and the real libcurl sits next to it as xcurl_real.dll. Both letter-cases of
# the name are written when the title uses them: the shipped Minecraft directory
# has been seen with XCurl.dll and Xcurl.dll side by side, and which one the
# loader picks on a case-sensitive filesystem depends on how the game spelled it.
#
# Anything genuinely shipped by the title is preserved as *.xodus-orig on first
# install, so this is reversible. Re-running is idempotent: only a real file is
# ever displaced, never a backup we made earlier.
set -Eeuo pipefail

TITLE="${1:?usage: install.sh TITLE_DIR [SET_DIR]}"
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SET="${2:-$SRC/build/set}"

[ -d "$TITLE" ] || { echo "!! no such directory: $TITLE" >&2; exit 1; }
[ -f "$SET/XCurl.dll" ] || { echo "!! no set at $SET; run scripts/build.sh first" >&2; exit 1; }

# Back up dest only if it is a real file we have not already backed up. A second
# run must not "back up" our own installed DLL over the genuine original.
put() {
  local from="$1" dest="$2"
  if [ -e "$dest" ] && [ ! -e "$dest.xodus-orig" ]; then
    echo "   preserving $(basename "$dest") -> $(basename "$dest").xodus-orig"
    mv "$dest" "$dest.xodus-orig"
  fi
  cp -f "$from" "$dest"
}

echo "== Installing into $TITLE"
for f in "$SET"/*.dll "$SET"/cacert.pem; do
  [ -e "$f" ] || continue
  case "$(basename "$f")" in
    XCurl.dll) continue ;;   # handled below, with its case variants
  esac
  put "$f" "$TITLE/$(basename "$f")"
done

installed=0
for name in XCurl.dll Xcurl.dll; do
  # Only claim a spelling the title already uses; creating the other one would
  # add a file the game never asked for and that no uninstall would know about.
  if [ -e "$TITLE/$name" ] || [ -e "$TITLE/$name.xodus-orig" ]; then
    put "$SET/XCurl.dll" "$TITLE/$name"; installed=$((installed+1))
  fi
done
if [ "$installed" -eq 0 ]; then
  put "$SET/XCurl.dll" "$TITLE/XCurl.dll"; installed=1
fi

echo "   ok: XCurl.dll (x$installed) + xcurl_real.dll + runtime closure + cacert.pem"
echo "   revert: for f in $TITLE/*.xodus-orig; do mv \"\$f\" \"\${f%.xodus-orig}\"; done"
