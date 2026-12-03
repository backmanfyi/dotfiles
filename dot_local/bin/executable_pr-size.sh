#!/usr/bin/env bash
# pr-size.sh: size check for the current branch against Google's small-CL
# heuristics (https://google.github.io/eng-practices/review/developer/small-cls.html).
#
#   scripts/pr-size.sh [base]     base defaults to origin/HEAD, then origin/main
#
# Counts added + deleted lines between the merge base and HEAD (committed work
# only). Lockfiles and common generated files are reported separately and not
# counted. A deleted file counts as one line, as Google suggests. The verdict
# is a heuristic: reviewer judgment wins.
#
# Binary files have no line count. A "binary:" line names how many there are.
# In-tree .gitattributes files are ignored, so the change under review cannot
# mark its own files as binary to hide their lines.
#
# Exit codes: 0 = OK or CONSIDER, 2 = SPLIT, 1 = usage or git error.
#
# Canonical source: ~/.hermes/skills/software-development/pr-authoring/scripts/pr-size.sh (pr-authoring skill)
# Version: 1.1.0
# Vendored copies must stay byte-identical (check with cmp): kontainer .github/scripts/pr-size.sh, dotfiles dot_local/bin/executable_pr-size.sh. Edit only the canonical copy.
set -euo pipefail

die() { printf 'pr-size: %s\n' "$1" >&2; exit 1; }

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not inside a git repository"

base=${1:-}
if [[ -z $base ]]; then
  base=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  [[ -n $base ]] || base=origin/main
fi
git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "unknown base: $base (pass one, e.g. origin/main)"
mb=$(git merge-base "$base" HEAD) || die "no merge base between $base and HEAD"

# Lockfiles and generated files: reviewed by skimming, not counted. Matched on
# the (new) path of each changed file.
noise_re='(^|/)(package-lock[.]json|pnpm-lock[.]yaml|yarn[.]lock|bun[.]lockb|Cargo[.]lock|go[.]sum|poetry[.]lock|uv[.]lock|Gemfile[.]lock|composer[.]lock|[.]terraform[.]lock[.]hcl)$|[.]min[.](js|css)$|[.]snap$|[.]pb[.]go$|_pb2[.]pyi?$|(^|/)(generated|__generated__|vendor|dist)/'

# The .gitattributes files in HEAD belong to the change under review. A
# "* -diff" or "* binary" line there would turn every file into a binary row
# with no line count. Read attributes from the empty tree instead. Git without
# --attr-source (2.39.5 on the dev VM) runs inside the git directory with that
# directory as its work tree: it holds no .gitattributes files. (--text does
# not help: numstat still reports "-diff" files as binary.)
empty_tree=$(git hash-object -t tree /dev/null) || die "cannot compute the empty tree id"
if git --attr-source="$empty_tree" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
  gdiff() { git --attr-source="$empty_tree" diff -M "$@"; }
else
  git_dir=$(git rev-parse --absolute-git-dir) || die "cannot find the git directory"
  gdiff() { (cd "$git_dir" && GIT_DIR=$git_dir GIT_WORK_TREE=$git_dir git diff -M "$@"); }
fi

# One full-tree diff with rename detection, so every count uses the same
# rename pairing. name-status gives deleted paths; numstat gives line counts.
deleted=$(gdiff --name-status "$mb" HEAD | awk -F'\t' '$1 == "D" { print $2 }')
read -r lines files bin_files deleted_files noise_lines noise_files < <(
  gdiff --numstat "$mb" HEAD | DELS="$deleted" awk -F'\t' -v re="$noise_re" '
    BEGIN { n = split(ENVIRON["DELS"], d, "\n"); for (i = 1; i <= n; i++) if (d[i] != "") del[d[i]] = 1 }
    {
      path = $3
      # Renames: "dir/{old => new}/f" or "old => new". Keep the new path.
      if (match(path, /[{][^}]* => [^}]*[}]/)) {
        inner = substr(path, RSTART + 1, RLENGTH - 2)
        path = substr(path, 1, RSTART - 1) substr(inner, index(inner, " => ") + 4) substr(path, RSTART + RLENGTH)
        gsub(/\/\/+/, "/", path)
      } else if (index(path, " => ")) {
        path = substr(path, index(path, " => ") + 4)
      }
      if (path ~ re) { if ($1 != "-") nl += $1 + $2; nf++; next }
      files++
      if ($1 == "-") { bin++; next }
      if (path in del) { dl++; lines += 1; next }
      lines += $1 + $2
    }
    END { printf "%d %d %d %d %d %d\n", lines, files, bin, dl, nl, nf }')

commits=$(git rev-list --count "$mb..HEAD")

printf 'base:            %s (merge base %s)\n' "$base" "$(git rev-parse --short "$mb")"
printf 'commits:         %d\n' "$commits"
printf 'counted lines:   %d (added + deleted; %d deleted file(s) count as 1 line each)\n' "$lines" "$deleted_files"
printf 'counted files:   %d (%d binary)\n' "$files" "$bin_files"
printf 'not counted:     %d line(s) in %d lockfile/generated file(s)\n' "$noise_lines" "$noise_files"
if (( bin_files > 0 )); then
  printf 'binary:          %d file(s) with no line count; name them in the PR body\n' "$bin_files"
fi

if (( files == 0 )); then
  echo "verdict:         EMPTY: no committed changes against $base"
  exit 0
fi

# Spread: many files with few lines each is hard to review even if small.
spread=""
if (( files >= 25 && lines / files < 15 )); then
  spread=" Changes are spread thin over $files files; consider grouping by area."
fi

if (( lines >= 1000 )); then
  echo "verdict:         SPLIT: about 1000+ lines is usually too large. See references/small-prs.md.$spread"
  exit 2
elif (( lines > 400 || files >= 50 )); then
  echo "verdict:         CONSIDER: look hard for a split; if you keep it, justify the size in the body.$spread"
elif (( lines > 150 )); then
  echo "verdict:         OK: reasonable, check it is still one self-contained change.$spread"
else
  echo "verdict:         OK: small.$spread"
fi
exit 0
