#!/bin/bash
# Check the tree for terms that must not be published.
# Usage: scripts/check-public.sh DENYLIST [ROOT]
#   DENYLIST: file with one Perl regex per line (case-insensitive); blank lines and '#' lines ignored.
#   ROOT: tree to scan (default: the repository root, the parent of this script's directory).
# Scans every file git would publish (tracked plus untracked, not ignored); without git, every file
# outside .build. Exits 1 and lists the matches if any term is found.
set -euo pipefail
deny=${1:?usage: check-public.sh DENYLIST [ROOT]}
root=${2:-$(cd "$(dirname "$0")/.." && pwd)}
[ -r "$deny" ] || { echo "cannot read $deny" >&2; exit 2; }
cd "$root"
if git -C . rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  mapfile -d '' files < <(git ls-files -z --cached --others --exclude-standard -- . | sort -zu)
else
  mapfile -d '' files < <(find . -path ./.build -prune -o -type f -print0)
fi
status=0
while IFS= read -r pat || [ -n "$pat" ]; do
  case "$pat" in ''|'#'*) continue ;; esac
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    if hits=$(grep -nIiP -- "$pat" "$f" 2>/dev/null); then
      while IFS= read -r h; do echo "$f:${h%%:*}: matches /$pat/"; done <<<"$hits"
      status=1
    fi
  done
  # file names too
  if printf '%s\n' "${files[@]}" | grep -qiP -- "$pat"; then
    printf '%s\n' "${files[@]}" | grep -iP -- "$pat" | sed "s|\$|: file name matches /$pat/|"; status=1
  fi
done < "$deny"
[ $status -eq 0 ] && echo "check-public: clean (${#files[@]} files)"
exit $status
