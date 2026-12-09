#!/bin/bash
# check-public.sh: fails if what would be published carries strings that must not be. Checks the tree that
# `git archive HEAD` exports (so files marked export-ignore in .gitattributes are left out, as they are in the
# public repository), picture metadata included, and the built apps. The list is Local/deny.txt, one string per
# line, matched in any case in text and in the exact case in binary files; the file itself is not in git.
# Run from the repository root before every push of the public tree.
#
#   tools/check-public.sh            # checks HEAD: commit first
#   tools/check-public.sh <dir>      # checks an exported tree already on disk instead (its .git is skipped:
#                                    # the commit author is public by design)
#
# A <dir> with an app inside (a mounted DMG copied out) also reports the binary: its signature carries the
# certificate (developer name, team ID) and Swift symbol names carry words like "owner". Look at what matched
# with `codesign --remove-signature` on a copy before treating it as a leak.
set -u
cd "$(git rev-parse --show-toplevel)" || exit 2
[ -f Local/deny.txt ] || { echo "note: no Local/deny.txt, personal strings not checked"; exit 0; }
if [ $# -ge 1 ]; then
  tree=$1
else
  [ -z "$(git status --porcelain --untracked-files=no)" ] || echo "note: uncommitted changes are not checked (HEAD is)"
  tree=$(mktemp -d)
  trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$tree"' EXIT
  git archive HEAD | tar -x -C "$tree"
fi
status=0
bins=$(ls build/Timbre.app/Contents/MacOS/Timbre build/release/Timbre.app/Contents/MacOS/Timbre 2>/dev/null)
n=0
while IFS= read -r word || [ -n "$word" ]; do
  n=$((n + 1))
  [ -z "$word" ] && continue
  # text in any case; binary files (pictures, icons) only in the exact case, or compressed bytes match by chance
  found=$( { grep -r -I -i -l -F --exclude-dir=.git -- "$word" "$tree"; grep -r -a -l -F --exclude-dir=.git -- "$word" "$tree"; } 2>/dev/null | sort -u |
          sed "s|^$tree/||" | grep -v -x 'tools/check-public.sh')
  if [ -n "$found" ]; then echo "deny string #$n found in:"; echo "$found" | sed 's/^/  /'; status=1; fi
  for bin in $bins; do
    # The team ID is part of the code signature by design; check only the code and its strings.
    if LC_ALL=C strings -a "$bin" | grep -q -i -F -- "$word" && ! codesign -dv "$bin" 2>&1 | grep -q -i -F -- "$word"; then
      echo "deny string #$n found in $bin"; status=1
    fi
  done
done < Local/deny.txt
big=$(find "$tree" -path "$tree/.git" -prune -o -type f -size +10M -print | sed "s|^$tree/||")
if [ -n "$big" ]; then echo "files over 10 MB:"; echo "$big" | sed 's/^/  /'; status=1; fi
[ $status -eq 0 ] && echo "check-public: clean ($(find "$tree" -path "$tree/.git" -prune -o -type f -print | wc -l | tr -d ' ') files, $n strings)"
exit $status
