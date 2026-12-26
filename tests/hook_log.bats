#!/usr/bin/env bats

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  setup_fake_home
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
}

teardown() {
  teardown_fake_home
}

log_file() {
  echo "$HOME/.argus/logs/guard-decisions.jsonl"
}

log_lines() {
  local file
  file="$(log_file)"
  [ -f "$file" ] || { echo "missing log: $file" >&2; return 1; }
  wc -l < "$file"
}

last_log() {
  tail -n 1 "$(log_file)"
}

assert_log_has_no_secret_text() {
  # The log must contain no secret-shaped text (scrub scan must pass).
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$(log_file)"
  [ "$status" -eq 0 ] || { echo "scrub scan failed: $output" >&2; return 1; }
}

assert_log_field() {
  local line="$1" field="$2" expected="$3"
  local actual
  actual="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]])' "$line" "$field")"
  [ "$actual" = "$expected" ] || { echo "expected $field=$expected got $actual in $line" >&2; return 1; }
}

@test "hook_log.py writes one JSON line with required fields" {
  run python3 -c '
import sys, time, os
sys.path.insert(0, sys.argv[1])
from hook_log import log_decision
log_decision("test-hook", "Bash", "allow", "ok", time.monotonic())
' "$REPO_ROOT/hooks"
  [ "$status" -eq 0 ]
  [ "$(log_lines)" -eq 1 ]
  line="$(last_log)"
  assert_log_field "$line" hook "test-hook"
  assert_log_field "$line" tool "Bash"
  assert_log_field "$line" decision "allow"
  assert_log_field "$line" reason "ok"
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert "ts" in d and d["ts"].endswith("Z"); assert isinstance(d["duration_ms"], int) and d["duration_ms"] >= 0' "$line"
  assert_log_has_no_secret_text
}

@test "hook_log.py rotates at 5 MB and keeps 3 files" {
  run python3 -c '
import sys, time, os
sys.path.insert(0, sys.argv[1])
from hook_log import log_decision, log_path
p = log_path()
p.parent.mkdir(parents=True, exist_ok=True)
# Pre-fill to just over 5 MB.
p.write_text("x" * (5 * 1024 * 1024 + 1))
log_decision("test-hook", "Bash", "allow", "rotated", time.monotonic())
' "$REPO_ROOT/hooks"
  [ "$status" -eq 0 ]
  [ -f "$(log_file)" ]
  [ -f "$(log_file).1" ]
  # New log should contain our entry.
  run grep -c '"reason":"rotated"' "$(log_file)"
  [ "$status" -eq 0 ]
  [ "$output" = "1" ]
}

@test "hook-log-summary prints counts and error lines for a window" {
  mkdir -p "$HOME/.argus/logs"
  cat > "$(log_file)" <<'JSONL'
{"ts":"2099-01-01T00:00:00.000000Z","hook":"demo","tool":"Bash","decision":"allow","reason":"allow","duration_ms":1}
{"ts":"2099-01-01T00:00:01.000000Z","hook":"demo","tool":"Bash","decision":"block","reason":"blocked","duration_ms":2}
{"ts":"2099-01-01T00:00:02.000000Z","hook":"demo","tool":"Bash","decision":"error","reason":"parse_error","duration_ms":3}
JSONL
  # Use a big window and a fixed now by setting log content in the future? Easier: use --since with a very large window.
  run python3 "$REPO_ROOT/scripts/hook-log-summary" --since 99999h --log "$(log_file)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"demo | 1 | 1 | 1 | 3"* ]]
  [[ "$output" == *"errors: 1"* ]]
  [[ "$output" == *'"reason":"parse_error"'* ]]
}

@test "hook-log-summary --since 24h runs and reports no entries on empty log" {
  run python3 "$REPO_ROOT/scripts/hook-log-summary" --since 24h --log "$HOME/.argus/logs/missing.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no entries in window"* ]]
}

# --- per-guard: secret-shape-guard ---

@test "secret-shape-guard logs allow, block and error decisions" {
  # allow
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}'
  [ "$status" -eq 0 ]
  # block
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< '{"tool_name":"Bash","tool_input":{"command":"printenv"}}'
  [ "$status" -eq 2 ]
  # error
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< 'not json'
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='secret-shape-guard' for l in lines)
assert lines[0]['reason']=='allow'
assert lines[1]['reason']=='env_dump'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: issue-close-guard ---

@test "issue-close-guard logs allow, block and error decisions" {
  # allow
  run python3 "$REPO_ROOT/hooks/issue-close-guard.py" <<< '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"echo hello"}}'
  [ "$status" -eq 0 ]
  # block
  run python3 "$REPO_ROOT/hooks/issue-close-guard.py" <<< '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"gh issue close 1 -R o/r"}}'
  [ "$status" -eq 2 ]
  # error
  run python3 "$REPO_ROOT/hooks/issue-close-guard.py" <<< 'not json'
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='issue-close-guard' for l in lines)
assert lines[1]['reason']=='close_issue'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: one-repo-guard ---

@test "one-repo-guard logs allow, block and error decisions" {
  # allow (not a bash tool)
  run python3 "$REPO_ROOT/hooks/one-repo-guard.py" <<< '{"tool_name":"Read","cwd":"/tmp","tool_input":{"file_path":"/tmp/x"}}'
  [ "$status" -eq 0 ]
  # block (cross-repo commit in worker worktree)
  make_repo() { mkdir -p "$1"; git -C "$1" init -q -b main; echo hi > "$1/f"; git -C "$1" add f; git -C "$1" commit -q -m init; }
  PRIMARY="$HOME/repos/demo"
  OTHER="$HOME/repos/other"
  WORKTREES="$HOME/.t3/worktrees"
  make_repo "$PRIMARY"
  make_repo "$OTHER"
  mkdir -p "$WORKTREES/demo"
  git -C "$PRIMARY" worktree add -q -b feature/existing "$WORKTREES/demo/existing"
  run python3 "$REPO_ROOT/hooks/one-repo-guard.py" <<< "{\"tool_name\":\"Bash\",\"cwd\":\"$WORKTREES/demo/existing\",\"tool_input\":{\"command\":\"git -C $OTHER commit -m x\"}}"
  [ "$status" -eq 2 ]
  # error
  run python3 "$REPO_ROOT/hooks/one-repo-guard.py" <<< 'not json'
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='one-repo-guard' for l in lines)
assert lines[1]['reason']=='cross_repo'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: merge-gate ---

@test "merge-gate logs allow, block and error decisions" {
  # allow
  run python3 "$REPO_ROOT/hooks/merge-gate.py" <<< '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"echo hello"}}'
  [ "$status" -eq 0 ]
  # block
  run python3 "$REPO_ROOT/hooks/merge-gate.py" <<< '{"tool_name":"Bash","cwd":"/tmp","tool_input":{"command":"git push --force origin main"}}'
  [ "$status" -eq 2 ]
  # error
  run python3 "$REPO_ROOT/hooks/merge-gate.py" <<< 'not json'
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='merge-gate' for l in lines)
assert lines[1]['reason']=='protected_force_push'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: deploy-gate ---

@test "deploy-gate logs allow, block and error decisions" {
  # allow
  run python3 "$REPO_ROOT/hooks/deploy-gate.py" <<< '{"tool_name":"Bash","permission_mode":"default","tool_input":{"command":"echo hello"}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # block (ask in default mode is a block decision)
  run python3 "$REPO_ROOT/hooks/deploy-gate.py" <<< '{"tool_name":"Bash","permission_mode":"default","tool_input":{"command":"git push origin 1a2b3c4:deploy"}}'
  [ "$status" -eq 0 ]
  [[ "$output" == *'"permissionDecision": "ask"'* ]]
  # error
  run python3 "$REPO_ROOT/hooks/deploy-gate.py" <<< 'not json'
  [ "$status" -eq 0 ]
  [[ "$output" == *'"permissionDecision": "deny"'* ]]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='deploy-gate' for l in lines)
assert lines[0]['reason']=='allow'
assert lines[1]['reason']=='deploy_push'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: worktree-policy ---

@test "worktree-policy logs allow, block and error decisions" {
  PRIMARY="$HOME/repos/demo"
  mkdir -p "$PRIMARY"
  git -C "$PRIMARY" init -q -b main
  echo hi > "$PRIMARY/README.md"
  git -C "$PRIMARY" add README.md
  git -C "$PRIMARY" -c user.email=test@example.com -c user.name=t commit -q -m init

  # allow
  run bash -c 'echo "{\"tool_name\":\"Bash\",\"cwd\":\"/tmp\",\"tool_input\":{\"command\":\"echo hello\"}}" | python3 "$1" guard' _ "$REPO_ROOT/hooks/worktree-policy.py"
  [ "$status" -eq 0 ]
  # block
  run bash -c 'echo "{\"tool_name\":\"Edit\",\"cwd\":\"/tmp\",\"tool_input\":{\"file_path\":\"$2/README.md\"}}" | python3 "$1" guard' _ "$REPO_ROOT/hooks/worktree-policy.py" "$PRIMARY"
  [ "$status" -eq 2 ]
  # error
  run bash -c 'echo "not json" | python3 "$1" guard' _ "$REPO_ROOT/hooks/worktree-policy.py"
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='worktree-policy' for l in lines)
assert lines[1]['reason']=='primary_write'
assert lines[2]['reason']=='parse_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: verify-claim ---

@test "verify-claim logs allow, block and error decisions" {
  # Build a fake gh that fails for "merged 1" and succeeds for "merged 2".
  FAKE_BIN="$HOME/bin"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *"number,state,mergedAt"* ]]; then
  if [[ "$*" == *" 2 "* || "$*" == *"#2"* ]]; then
    echo '{"number":2,"state":"MERGED","mergedAt":"2026-01-01T00:00:00Z"}'
    exit 0
  fi
  echo '{"number":1,"state":"OPEN","mergedAt":null}'
  exit 0
fi
echo "unsupported fake gh: $*" >&2
exit 1
SH
  chmod +x "$FAKE_BIN/gh"
  export GH_BIN="$FAKE_BIN/gh"

  # allow (merged)
  run bash "$REPO_ROOT/hooks/verify-claim.sh" merged 2
  [ "$status" -eq 0 ]
  # block (not merged)
  run bash "$REPO_ROOT/hooks/verify-claim.sh" merged 1
  [ "$status" -eq 1 ]
  # error (usage)
  run bash "$REPO_ROOT/hooks/verify-claim.sh"
  [ "$status" -eq 2 ]
  # error (refused gh read)
  run bash "$REPO_ROOT/hooks/verify-claim.sh" resolution 99
  [ "$status" -eq 3 ]

  [ "$(log_lines)" -eq 4 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error','error']
assert all(l['hook']=='verify-claim' for l in lines)
assert lines[0]['reason']=='pass'
assert lines[1]['reason']=='fail'
assert lines[2]['reason']=='usage_error'
assert lines[3]['reason']=='read_error'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: scrub-scan ---

@test "scrub-scan logs allow, block and error decisions" {
  local clean="$HOME/clean.txt"
  printf 'clean readme text\n' > "$clean"
  local leak="$HOME/leak.txt"
  local at="@" dot="."
  printf 'contact alice%smail%sinvalid-tld-example%sorg\n' "$at" "$dot" "$dot" > "$leak"

  # allow
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$clean"
  [ "$status" -eq 0 ]
  # block
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$leak"
  [ "$status" -eq 1 ]
  # error (missing file)
  run bash "$REPO_ROOT/scripts/scrub-scan.sh" --file "$HOME/nope.txt"
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='scrub-scan' for l in lines)
assert lines[0]['reason']=='pass'
assert lines[1]['reason']=='findings'
assert lines[2]['reason']=='unreadable_file'
PY
  assert_log_has_no_secret_text
}

# --- per-guard: anti-slop ---

@test "anti-slop logs allow, block and error decisions" {
  # allow (local check passes on canonical copy)
  run bash "$REPO_ROOT/scripts/anti-slop-check.sh" --local
  [ "$status" -eq 0 ]

  # block (drifted canonical copy)
  ALT="$HOME/alt"
  mkdir -p "$ALT/tools" "$ALT/scripts"
  cp -R "$REPO_ROOT/tools/anti-slop" "$ALT/tools/anti-slop"
  cp "$REPO_ROOT/scripts/anti-slop-lib.sh" "$ALT/scripts/anti-slop-lib.sh"
  cp "$REPO_ROOT/scripts/anti-slop-check.sh" "$ALT/scripts/anti-slop-check.sh"
  cp "$REPO_ROOT/scripts/hook-log.sh" "$ALT/scripts/hook-log.sh"
  echo "// drift" >> "$ALT/tools/anti-slop/canonical/index.ts"
  run bash "$ALT/scripts/anti-slop-check.sh" --local
  [ "$status" -eq 1 ]

  # error (usage)
  run bash "$REPO_ROOT/scripts/anti-slop-check.sh" --bogus
  [ "$status" -eq 2 ]

  [ "$(log_lines)" -eq 3 ]
  python3 - <<'PY' "$(log_file)"
import json,sys
lines=[json.loads(l) for l in open(sys.argv[1])]
assert [l['decision'] for l in lines] == ['allow','block','error']
assert all(l['hook']=='anti-slop' for l in lines)
assert lines[0]['reason']=='pass'
assert lines[1]['reason']=='canonical_drift'
assert lines[2]['reason']=='usage_error'
PY
  assert_log_has_no_secret_text
}

# --- logging failure does not change decision ---

@test "a read-only log directory leaves guard decisions unchanged" {
  mkdir -p "$HOME/.argus/logs"
  chmod 000 "$HOME/.argus/logs"
  trap 'chmod 700 "$HOME/.argus/logs" 2>/dev/null || true' RETURN

  # secret-shape-guard: block still blocks
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< '{"tool_name":"Bash","tool_input":{"command":"printenv"}}'
  [ "$status" -eq 2 ]
  [[ "$output" == *"Blocked by secret-shape-guard"* ]]

  # secret-shape-guard: allow still allows
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< '{"tool_name":"Bash","tool_input":{"command":"echo hello"}}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  # deploy-gate: ask still asks
  run python3 "$REPO_ROOT/hooks/deploy-gate.py" <<< '{"tool_name":"Bash","permission_mode":"default","tool_input":{"command":"git push origin 1a2b3c4:deploy"}}'
  [ "$status" -eq 0 ]
  [[ "$output" == *'"permissionDecision": "ask"'* ]]

  # verify-claim: usage still exits 2
  run bash "$REPO_ROOT/hooks/verify-claim.sh"
  [ "$status" -eq 2 ]
}
