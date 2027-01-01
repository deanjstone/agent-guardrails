load test_helper.bash

# hooks/secret-shape-guard.py: a PreToolUse guard that blocks command shapes
# which print a secret into the session transcript.
#
# The commands are assembled from fragments ("cu""rl") so that this file, and a
# session that edits it, never holds a whole credential-shaped command for the
# transcript secret scan to report.

setup() {
  REPO_ROOT="$(repo_root)"
  CURL="cu""rl"
  CRED="ali""ce:won""derland"
}

# guard <command> [tool]
guard() {
  local payload
  payload="$(jq -nc --arg tool "${2:-Bash}" --arg command "$1" \
    '{tool_name:$tool, cwd:"/tmp", tool_input:{command:$command}}')"
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< "$payload"
}

# guard_read <file_path>
guard_read() {
  local payload
  payload="$(jq -nc --arg path "$1" '{tool_name:"Read", tool_input:{file_path:$path}}')"
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< "$payload"
}

blocked() {
  [ "$status" -eq 2 ]
  [[ "$output" == *"secret-shape-guard"* ]]
}

allowed() {
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# expect_each <blocked|allowed> <command>...: run the guard on every command in
# one Python process (fixtures/secret-shape-guard-batch.py drives the guard's
# own main() per command) and fail on the first whose result is wrong, naming it.
expect_each() {
  local expect="$1" cmd index=0 verdicts
  shift
  verdicts="$(jq -nc --args '$ARGS.positional[] | {tool_name:"Bash", cwd:"/tmp", tool_input:{command:.}}' "$@" \
    | python3 -I "$REPO_ROOT/tests/fixtures/secret-shape-guard-batch.py" "$REPO_ROOT/hooks/secret-shape-guard.py" "$expect")"
  [ "$(wc -l <<<"$verdicts")" -eq "$#" ] || { echo "batch returned: $verdicts" >&2; return 1; }
  while IFS= read -r verdict; do
    [ "$verdict" = ok ] || { echo "case: ${*:$((index + 1)):1} -> $verdict" >&2; return 1; }
    index=$((index + 1))
  done <<<"$verdicts"
}

# --- curl credentials on the command line ------------------------------------

@test "curl with a literal credential on the command line is blocked" {
  expect_each blocked \
    "$CURL -s -u $CRED https://example.com" \
    "$CURL -u '$CRED' https://example.com" \
    "$CURL --user=$CRED https://example.com" \
    "$CURL -fsSu $CRED https://example.com" \
    "python3 - <<'PY'
import subprocess
subprocess.run('$CURL -o /dev/null -u $CRED http://127.0.0.1:8384', shell=True)
PY"
}

@test "curl with a variable credential, a prompting user name or none is allowed" {
  expect_each allowed \
    "$CURL -u \"alice:\$TOKEN\" https://example.com" \
    "$CURL -u \"\${USER_NAME}:\${PASSWORD}\" https://example.com" \
    "$CURL -u alice https://example.com" \
    "$CURL -fsSL https://example.com/u/-u"
}

# --- MCP config dumps ---------------------------------------------------------

@test "claude mcp get and claude mcp list are blocked" {
  expect_each blocked "claude mcp get github" "claude mcp list"
}

@test "claude mcp add is allowed" {
  guard "claude mcp add -s user demo -- node server.js"
  allowed
}

# --- .env files to stdout -----------------------------------------------------

@test "printing a .env file to stdout is blocked" {
  expect_each blocked \
    "cat apps/web/.env" \
    "tail -n 5 .env.local" \
    "grep API .env"
}

@test "counting or testing .env lines, a .env.example and sourcing a .env are allowed" {
  expect_each allowed \
    "grep -c API .env && grep -q API .env" \
    "cat .env.example" \
    "set -a; . ./.env; set +a"
}

# --- Bitwarden output to the terminal ------------------------------------------

@test "Bitwarden output printed to the terminal is blocked" {
  expect_each blocked \
    "bw get password some-item --session \"\$S\"" \
    "S=\$(bitwarden-session); bw get item some-item --session \"\$S\"" \
    "items=\$(bw list items --search x)" \
    "bws secret get 0000 --access-token \"\$BWS_ACCESS_TOKEN\""
}

@test "Bitwarden output captured or piped into its consumer, and bw status, are allowed" {
  expect_each allowed \
    "T=\$(bw get password some-item --session \"\$S\" --nointeraction); export T" \
    "bw get password some-item --session \"\$S\" | gh secret set NAME" \
    "bw status | jq -r .status"
}

# --- environment dumps --------------------------------------------------------

@test "an environment dump is blocked" {
  expect_each blocked "env" "env | grep -i token" "printenv" "export -p"
}

@test "env running a command with an assignment, and set with options, are allowed" {
  expect_each allowed "env FOO=1 bash -c 'echo ok'" "set -euo pipefail"
}

# --- Secrets Manager (bws) shapes that print or store a value -------------------

@test "bws output whose value is printed, or a bws create or edit that prints its result, is blocked" {
  expect_each blocked \
    "bws secret list -o json | jq -r '.[].value'" \
    "bws secret get 0000 | jq -r .value" \
    "bws secret create NAME \"\$VALUE\" PROJECT" \
    "bws secret edit --id 0000 --value \"\$VALUE\"" \
    "bws secret create NAME \"\$VALUE\" PROJECT --output json"
}

@test "a bws create or edit with a literal value is blocked, even with -o none" {
  expect_each blocked \
    "bws secret create NAME literal-value PROJECT -o none" \
    "bws secret edit --id 0000 --value literal-value -o none"
}

@test "a bws create or edit with a variable value and -o none, and a jq filter on key, are allowed" {
  expect_each allowed \
    "bws secret create NAME \"\$VALUE\" PROJECT -o none" \
    "bws secret edit --id 0000 --value \"\$VALUE\" -o none" \
    "bws secret list -o json | jq -r '.[].key'" \
    "bws secret list -o json | jq -r '.[].key' | sort"
}

@test "a bws call that passes --access-token on the command line is blocked" {
  expect_each blocked \
    "bws secret list --access-token \"\$BWS_ACCESS_TOKEN\"" \
    "bws run --access-token=\"\$T\" -- ./deploy.sh"
}

@test "reading the Bitwarden token or master-password file is blocked" {
  expect_each blocked \
    "cat ~/.bws_token" \
    "head -1 \"\$HOME/.bw_master\"" \
    "tail -n 1 /home/user/.bws_token"
}

@test "a bare private-value.sh call that prints its value is blocked, a captured one is allowed" {
  expect_each blocked "scripts/private-value.sh CF_TOKEN" "./scripts/private-value.sh CF_TOKEN; echo done"
  expect_each allowed \
    "CF_TOKEN=\$(scripts/private-value.sh CF_TOKEN)" \
    "scripts/private-value.sh CF_TOKEN | wc -c"
}

@test "bws run that dumps the environment is blocked, bws run of a script is allowed" {
  expect_each blocked "bws run -- printenv" "bws run --project p -- env"
  expect_each allowed "bws run -- ./deploy.sh" "bws run -- npm test"
}

# --- text that only names a blocked shape ---------------------
#
# A heredoc body fed to cat/gh/git, and a quoted argument of echo/printf/gh/git,
# is data: it reaches the transcript as text and is never run. Every shape that
# blocks above must pass there, and still block wherever it is run.

SHAPES=(
  "claude mcp list"
  "claude mcp get github"
  "cat apps/web/.env"
  "grep API .env"
  "bw get password some-item"
  "bws secret get 0000"
  "bw list items --search x"
  "printenv"
  "env"
)

# each_shape <blocked|allowed> <template>: run the guard once per shape, with @
# in the template replaced by the shape; fail on the first shape whose result is wrong.
each_shape() {
  local expect="$1" template="$2" shape cases=()
  for shape in "${SHAPES[@]}"; do
    cases+=("${template//@/$shape}")
  done
  expect_each "$expect" "${cases[@]}"
}

@test "a shape named only as text, in a heredoc body, echo, printf, --body or -m, is allowed" {
  each_shape allowed $'cat >> notes.md <<\'EOF\'\n- never run @ here\n@\nEOF'
  each_shape allowed $'gh pr create --title t --body-file - <<\'EOF\'\nThe guard blocks @.\nEOF'
  each_shape allowed $'git commit -F - <<-EOF\n\tblock @\n\t@\n\tEOF\ngit push'
  each_shape allowed "echo 'do not run @ here'"
  each_shape allowed "echo \"do not run @ here\" >> notes.md"
  each_shape allowed "printf '%s\\n' 'never: @'"
  each_shape allowed "gh pr comment 1 --body \"Do not run @ in a session\""
  each_shape allowed $'git commit -m "fix the guard\n\n@\nis blocked now"'
}

@test "a shape that is run, or whose text is the secret, is still blocked" {
  each_shape blocked "echo ok; @"
  each_shape blocked "true && @"
  each_shape blocked "echo x | @"
  each_shape blocked $'echo hi\n@'
  each_shape blocked $'# a comment\n@'
  each_shape blocked "bash -c '@'"
  each_shape blocked "bash -lc \"echo start; @\""
  each_shape blocked "eval '@'"
  each_shape blocked "ssh labbox '@'"
  each_shape blocked "timeout 5 bash -c '@'"
  each_shape blocked "docker exec app sh -c '@'"
  each_shape blocked $'bash <<\'EOF\'\n@\nEOF'
  each_shape blocked $'cat <<\'EOF\' | bash\n@\nEOF'
  each_shape blocked "echo '@' | sh"
  expect_each blocked \
    $'cat <<EOF\n$(cat .env)\nEOF' \
    "echo \"value: \$(claude mcp list)\"" \
    "echo 'unterminated; claude mcp list" \
    "echo 'run $CURL -u $CRED https://example.com'"
}

# --- scope ----------------------------------------------------------------------

@test "a PowerShell tool call is checked too" {
  guard "claude mcp list" PowerShell
  blocked
}

@test "the Read tool on a .env file is blocked, on a .env.example or any other file allowed" {
  guard_read /repo/.env.production
  blocked
  guard_read /repo/.env.example
  allowed
  guard_read /repo/src/env.ts
  allowed
}

@test "unreadable hook input is blocked, not allowed" {
  run python3 "$REPO_ROOT/hooks/secret-shape-guard.py" <<< 'not json'
  [ "$status" -eq 2 ]
  [[ "$output" == *"secret-shape-guard"* ]]
  [[ "$output" == *"could not parse"* ]]
}

@test "a crash inside the guard blocks the call, not exit 1" {
  run python3 - "$REPO_ROOT/hooks/secret-shape-guard.py" <<'PY'
import importlib.util, io, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
def boom(payload):
    raise RuntimeError("simulated crash")
guard.reason_for = boom
sys.stdin = io.StringIO('{"tool_name":"Bash","tool_input":{"command":"ls"}}')
sys.exit(guard.guarded_main())
PY
  [ "$status" -eq 2 ]
  [[ "$output" == *"secret-shape-guard"* ]]
  [[ "$output" == *"simulated crash"* ]]
}

# --- registration -----------------------------------------------------------------
