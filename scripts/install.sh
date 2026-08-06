#!/usr/bin/env bash
# Install a built set beside a GDK title.
#
#   scripts/install.sh TITLE_DIR [SET_DIR]
#
# The title loads its HTTP stack by name, so the shim is installed *as* XCurl.dll.
# It has libcurl linked in, so that file and the CA bundle are the whole set -
# nothing else needs to land here. Both letter-cases of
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

# A prior local build may have installed libcurl as a separate xcurl_real.dll
# plus its ~25-DLL runtime closure, from before libcurl was linked into
# XCurl.dll statically. Nothing loads those now, so put back whatever they
# displaced.
#
# Restore-only, deliberately. A file we displaced is identified beyond doubt by
# the *.xodus-orig we wrote beside it, and putting it back is exactly the undo.
# A file we *added* left no such marker - and on a directory another installer
# has also written to, "it looks like one of ours" is not good enough to delete
# on. An unused DLL beside the game is harmless; deleting someone else's is not.
# (This is not hypothetical: these names collide with what BedrockOnLinux
# installs, byte-for-byte, because both sets come from the same msys2 pins.)
#
# xcurl_real.dll is the one exception: nothing but this project has ever created
# that name, so it is unambiguously ours to remove.
CLOSURE="$SRC/build/work/root/mingw64/bin"
if [ -d "$CLOSURE" ]; then
  reverted=0
  for f in "$CLOSURE"/*.dll; do
    name="$(basename "$f")"
    [ -e "$TITLE/$name.xodus-orig" ] || continue
    mv -f "$TITLE/$name.xodus-orig" "$TITLE/$name"
    reverted=$((reverted+1))
  done
  if [ -e "$TITLE/xcurl_real.dll" ]; then
    rm -f "$TITLE/xcurl_real.dll"; reverted=$((reverted+1))
  fi
  [ "$reverted" -eq 0 ] ||
    echo "== Reverted $reverted DLLs left over from the old two-DLL layout"
fi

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

echo "   ok: XCurl.dll (x$installed) + cacert.pem"
echo "   revert: for f in $TITLE/*.xodus-orig; do mv \"\$f\" \"\${f%.xodus-orig}\"; done"
