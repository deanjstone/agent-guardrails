#!/usr/bin/env bash
# Body-file scan wrapper for `gh issue|pr create|comment|edit`:
# scans the body file (and any inline --body or --title) with scripts/scrub-scan.sh before
# invoking `gh`. Refuses to post on any finding (exit 1) or scanner/usage error (exit 2),
# and never prints a matched value.
#
#   bash scripts/gh-safe-post.sh issue create [gh args...]
#   bash scripts/gh-safe-post.sh issue comment <num> [gh args...]
#   bash scripts/gh-safe-post.sh issue edit <num> [gh args...]
#   bash scripts/gh-safe-post.sh pr create [gh args...]
#   bash scripts/gh-safe-post.sh pr comment <num> [gh args...]
#   bash scripts/gh-safe-post.sh pr edit <num> [gh args...]
#
# Env: GH_BIN (default gh); SCRUB_SCAN_SCRIPT (default <repo>/scripts/scrub-scan.sh).
set -euo pipefail

script_root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
GH_BIN="${GH_BIN:-gh}"
SCRUB_SCAN_SCRIPT="${SCRUB_SCAN_SCRIPT:-$script_root/scripts/scrub-scan.sh}"

usage() {
  echo "usage: $0 (issue|pr) (create|comment|edit) [gh args with --body-file|--body|--title]" >&2
  exit 2
}

[ "$#" -ge 2 ] || usage
noun="$1"
verb="$2"
case "$noun" in
  issue|pr) ;;
  *) usage ;;
esac
case "$verb" in
  create|comment|edit) ;;
  *) usage ;;
esac

tmp_files=()
cleanup() {
  local f
  for f in "${tmp_files[@]}"; do [ -z "$f" ] || rm -f "$f"; done
}
trap cleanup EXIT

make_temp() {
  local f
  f="$(mktemp)"
  tmp_files+=("$f")
  printf '%s' "$f"
}

scan_file() {
  local path="$1"
  local rc=0
  bash "$SCRUB_SCAN_SCRIPT" --file "$path" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "gh-safe-post: refused to post ($noun $verb)" >&2
    exit "$rc"
  fi
}

scan_targets=()
forward_args=("$noun" "$verb")
shift 2

while [ "$#" -gt 0 ]; do
  case "$1" in
    --body-file|-F)
      [ "$#" -ge 2 ] || usage
      file_arg="$2"
      if [ "$file_arg" = "-" ]; then
        stdin_tmp="$(make_temp)"
        cat > "$stdin_tmp"
        scan_targets+=("$stdin_tmp")
        forward_args+=("$1" "$stdin_tmp")
      else
        [ -f "$file_arg" ] && [ -r "$file_arg" ] || {
          echo "gh-safe-post: body file not readable: $file_arg" >&2
          exit 2
        }
        scan_targets+=("$file_arg")
        forward_args+=("$1" "$file_arg")
      fi
      shift 2
      ;;
    --body-file=*|-F=*)
      flag="${1%%=*}"
      file_arg="${1#*=}"
      if [ "$file_arg" = "-" ]; then
        stdin_tmp="$(make_temp)"
        cat > "$stdin_tmp"
        scan_targets+=("$stdin_tmp")
        forward_args+=("$flag=$stdin_tmp")
      else
        [ -f "$file_arg" ] && [ -r "$file_arg" ] || {
          echo "gh-safe-post: body file not readable: $file_arg" >&2
          exit 2
        }
        scan_targets+=("$file_arg")
        forward_args+=("$1")
      fi
      shift
      ;;
    --body|-b|--title|-t)
      [ "$#" -ge 2 ] || usage
      text_tmp="$(make_temp)"
      printf '%s\n' "$2" > "$text_tmp"
      scan_targets+=("$text_tmp")
      forward_args+=("$1" "$2")
      shift 2
      ;;
    --body=*|-b=*|--title=*|-t=*)
      val="${1#*=}"
      text_tmp="$(make_temp)"
      printf '%s\n' "$val" > "$text_tmp"
      scan_targets+=("$text_tmp")
      forward_args+=("$1")
      shift
      ;;
    *)
      forward_args+=("$1")
      shift
      ;;
  esac
done

if [ "${#scan_targets[@]}" -eq 0 ]; then
  echo "gh-safe-post: refused: no --body-file, --body or --title to scan (interactive or --fill posts bypass the scan)" >&2
  exit 2
fi

for target in "${scan_targets[@]}"; do
  scan_file "$target"
done

"$GH_BIN" "${forward_args[@]}"
