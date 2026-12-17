#!/usr/bin/env bash
# Post-time body scan backstop for GitHub issue, PR and comment events:
# reads the webhook payload from --event-path as a file (never interpolating body text into a
# shell command), scans it with scripts/scrub-scan.sh --file, hides (minimises) a matching
# comment or flags a matching issue/PR, and alerts the owner. Acts after posting: a backstop,
# not a gate. Never prints a matched value.
#
#   bash scripts/scrub-body-scan.sh --event-name <name> --event-path <file> \
#     [--repo <owner/repo>] [--config <file>] [--alert-user <login>] \
#     [--flag-label <label>] [--classifier <OUTDATED|OFF_TOPIC|ABUSE|SPAM>]
#
# Supported events: issues, issue_comment, pull_request, pull_request_review_comment.
# Exit 0 on clean (or bot actor), 1 on finding(s), 2 on usage or scanner error.
# Env: GH_BIN (default gh); SCRUB_SCAN_SCRIPT (default <repo>/scripts/scrub-scan.sh);
#      GITHUB_STEP_SUMMARY (optional path for sanitized markdown summary).
set -euo pipefail

script_root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
GH_BIN="${GH_BIN:-gh}"
SCRUB_SCAN_SCRIPT="${SCRUB_SCAN_SCRIPT:-$script_root/scripts/scrub-scan.sh}"

usage() {
  echo "usage: $0 --event-name <issues|issue_comment|pull_request|pull_request_review_comment> --event-path <file> [--repo <owner/repo>] [--config <file>] [--alert-user <login>] [--flag-label <label>] [--classifier <classifier>]" >&2
  exit 2
}

event_name=""
event_path=""
repo=""
config_arg=""
alert_user=""
flag_label="scrub-alert"
classifier="OUTDATED"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --event-name)
      [ "$#" -ge 2 ] || usage
      event_name="$2"
      shift 2
      ;;
    --event-path)
      [ "$#" -ge 2 ] || usage
      event_path="$2"
      shift 2
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage
      repo="$2"
      shift 2
      ;;
    --config)
      [ "$#" -ge 2 ] || usage
      config_arg="$2"
      shift 2
      ;;
    --alert-user)
      [ "$#" -ge 2 ] || usage
      alert_user="$2"
      shift 2
      ;;
    --flag-label)
      [ "$#" -ge 2 ] || usage
      flag_label="$2"
      shift 2
      ;;
    --classifier)
      [ "$#" -ge 2 ] || usage
      classifier="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

case "$event_name" in
  issues|issue_comment|pull_request|pull_request_review_comment) ;;
  *)
    echo "scrub-body-scan: unsupported event '$event_name'" >&2
    exit 2
    ;;
esac

[ -n "$event_path" ] && [ -f "$event_path" ] && [ -r "$event_path" ] || {
  echo "scrub-body-scan: event path is not a readable file: $event_path" >&2
  exit 2
}

command -v jq > /dev/null || { echo "scrub-body-scan: jq is not on PATH" >&2; exit 2; }

sender_login="$(jq -r '.sender.login // ""' "$event_path")"
if [ "$sender_login" = "github-actions[bot]" ]; then
  echo "scrub-body-scan: pass (skipped bot actor)"
  exit 0
fi

if [ -z "$repo" ]; then
  repo="$(jq -r '.repository.full_name // ""' "$event_path")"
fi
[ -n "$repo" ] || {
  echo "scrub-body-scan: repository could not be determined" >&2
  exit 2
}

tmp_files=()
# shellcheck disable=SC2329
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

body_file="$(make_temp)"
scan_out="$(make_temp)"
alert_file="$(make_temp)"

target_kind=""
number=""
node_id=""
target_url=""

case "$event_name" in
  issues)
    target_kind="issue"
    number="$(jq -r '.issue.number // ""' "$event_path")"
    target_url="$(jq -r '.issue.html_url // ""' "$event_path")"
    jq -r '(.issue.title // "") + "\n" + (.issue.body // "")' "$event_path" > "$body_file"
    ;;
  pull_request)
    target_kind="pull_request"
    number="$(jq -r '.pull_request.number // ""' "$event_path")"
    target_url="$(jq -r '.pull_request.html_url // ""' "$event_path")"
    jq -r '(.pull_request.title // "") + "\n" + (.pull_request.body // "")' "$event_path" > "$body_file"
    ;;
  issue_comment)
    target_kind="comment"
    number="$(jq -r '.issue.number // ""' "$event_path")"
    node_id="$(jq -r '.comment.node_id // ""' "$event_path")"
    target_url="$(jq -r '.comment.html_url // ""' "$event_path")"
    jq -r '.comment.body // ""' "$event_path" > "$body_file"
    ;;
  pull_request_review_comment)
    target_kind="comment"
    number="$(jq -r '.pull_request.number // ""' "$event_path")"
    node_id="$(jq -r '.comment.node_id // ""' "$event_path")"
    target_url="$(jq -r '.comment.html_url // ""' "$event_path")"
    jq -r '.comment.body // ""' "$event_path" > "$body_file"
    ;;
esac

scan_args=(--file "$body_file")
if [ -n "$config_arg" ]; then
  scan_args+=(--config "$config_arg")
fi

rc=0
bash "$SCRUB_SCAN_SCRIPT" "${scan_args[@]}" > "$scan_out" 2>&1 || rc=$?

if [ "$rc" -eq 0 ]; then
  echo "scrub-body-scan: pass (0 findings)"
  exit 0
fi

if [ "$rc" -ne 1 ]; then
  cat "$scan_out" >&2
  exit "$rc"
fi

# Extract rule IDs only; scrub-scan.sh already redacts values with --redact=100.
rules="$(awk '/^  [^ ]/ { print $1 }' "$scan_out" | sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
[ -n "$rules" ] || rules="unknown-rule"

echo "scrub-body-scan: FAIL ($event_name): matched rule(s): $rules"

action_note=""
write_denied=0

if [ "$target_kind" = "comment" ] && [ -n "$node_id" ]; then
  # shellcheck disable=SC2016
  mutation='mutation($id: ID!, $classifier: ReportedContentClassifiers!) { minimizeComment(input: {subjectId: $id, classifier: $classifier}) { minimizedComment { isMinimized } } }'
  if "$GH_BIN" api graphql -f "query=$mutation" -f "id=$node_id" -f "classifier=$classifier" > /dev/null 2>&1; then
    action_note="Comment hidden (minimised as ${classifier})."
  else
    write_denied=1
    action_note="Could not hide comment (token may be read-only, e.g. fork PR); manual hide/delete required."
  fi
elif [ "$target_kind" = "issue" ] || [ "$target_kind" = "pull_request" ]; then
  if [ -n "$number" ] && [ -n "$flag_label" ]; then
    if "$GH_BIN" issue edit "$number" -R "$repo" --add-label "$flag_label" > /dev/null 2>&1; then
      action_note="Flagged with label \`${flag_label}\`."
    else
      write_denied=1
      action_note="Could not apply label \`${flag_label}\` (missing label or read-only token, e.g. fork PR); manual edit required."
    fi
  else
    action_note="Flagged in workflow summary; manual edit required."
  fi
fi

{
  if [ -n "$alert_user" ]; then
    printf '@%s ' "$alert_user"
  fi
  # shellcheck disable=SC2016
  printf 'Scrub backstop alert (%s): matched rule(s) `%s`.\n\n' "$event_name" "$rules"
  printf -- '- Action: %s\n' "$action_note"
  if [ -n "$target_url" ]; then
    printf -- '- Target: %s\n' "$target_url"
  fi
  printf -- '- Next step: edit or delete the offending text and remove any leaked value from edit history.\n'
} > "$alert_file"

if [ -n "$number" ]; then
  if ! "$GH_BIN" issue comment "$number" -R "$repo" --body-file "$alert_file" > /dev/null 2>&1; then
    write_denied=1
  fi
fi

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    printf '## Scrub body scan backstop alert\n\n'
    cat "$alert_file"
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [ "$write_denied" -eq 1 ]; then
  echo "scrub-body-scan: note: one or more GitHub write actions were denied (read-only token or missing label)" >&2
fi

exit 1
