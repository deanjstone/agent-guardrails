load test_helper.bash

# hooks/deploy-gate.py: the PreToolUse deploy gate.
# Rules: the harness hook is the only gate; `ask` only in `default` permission mode, `deny`
# for every other or missing mode, `t3 auth` always denied; promotion is a fast-forward push to
# `deploy`; manual deploy paths are gated as well as bound to the deploy checkout.

setup() {
  REPO_ROOT="$(repo_root)"
  GATE="$REPO_ROOT/hooks/deploy-gate.py"
  setup_fake_home
  WORK="$(mktemp -d)"
}

teardown() {
  rm -rf "$WORK"
  teardown_fake_home
}

# gate_bash <command> [mode] [cwd] — mode "none" leaves permission_mode out.
gate_bash() {
  local mode="${2-default}" cwd="${3:-/tmp}"
  local payload
  payload="$(jq -nc --arg mode "$mode" --arg command "$1" --arg cwd "$cwd" \
    '{hook_event_name:"PreToolUse", tool_name:"Bash", cwd:$cwd,
      tool_input:{command:$command}}
     + (if $mode == "none" then {} else {permission_mode:$mode} end)')"
  run python3 "$GATE" <<< "$payload"
}

# gate_tool <tool_name> <tool_input json> [mode]
gate_tool() {
  local mode="${3:-default}"
  local payload
  payload="$(jq -nc --arg tool "$1" --argjson input "$2" --arg mode "$mode" \
    '{hook_event_name:"PreToolUse", tool_name:$tool, cwd:"/tmp",
      tool_input:$input, permission_mode:$mode}')"
  run python3 "$GATE" <<< "$payload"
}

decision() {
  jq -r '.hookSpecificOutput.permissionDecision' <<< "$output"
}

asked() {
  [ "$status" -eq 0 ]
  [ "$(decision)" = "ask" ]
}

denied() {
  [ "$status" -eq 0 ]
  [ "$(decision)" = "deny" ]
}

passed() {
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# --- permission mode: ask only in default ------------------------------------

@test "a promotion push asks in default mode" {
  gate_bash "git push origin 1a2b3c4:deploy" default
  asked
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")" == *"deploy-gate"* ]]
}

@test "a promotion push is denied in bypassPermissions (T3 full-access), every non-default mode and a missing mode" {
  gate_bash "git push origin 1a2b3c4:deploy" bypassPermissions
  denied
  local reason
  reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")"
  [[ "$reason" == *"Supervised"* ]]
  [[ "$reason" != *"approval-required"* ]]
  [[ "$reason" != *"default permission mode"* ]]
  for mode in auto acceptEdits plan dontAsk someFutureMode "" none; do
    gate_bash "git push origin 1a2b3c4:deploy" "$mode"
    denied || { echo "case: mode '$mode'" >&2; return 1; }
  done
}

@test "an ordinary command passes in every mode, with no output" {
  for mode in default bypassPermissions none; do
    gate_bash "git push -u origin feature/598-deploy-branch-pilot" "$mode"
    passed
  done
}

@test "input that is not JSON is denied" {
  run python3 "$GATE" <<< "not json"
  denied
}

# --- t3 auth: always denied ---------------------------------------------------

@test "t3 auth is denied even in default mode, behind a path, env prefix or bash -c" {
  gate_bash "t3 auth session issue" default
  denied
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")" == *"t3 auth"* ]]
  local cmd
  for cmd in \
    "/home/user/.local/share/pnpm/bin/t3 auth pairing create" \
    "FOO=1 t3 auth session issue" \
    "bash -c 't3 auth session issue --json'" \
    "echo \$(t3 auth session issue)"; do
    gate_bash "$cmd"
    denied || { echo "case: $cmd" >&2; return 1; }
  done
}

@test "t3 auth is denied when the binary is reached through a variable" {
  # The exact command a worker ran: the hook saw `$T3`, not `t3`.
  local worker_command
  worker_command='hdr=$(mktemp); T3=~/.t3/runtime/versions/0.1.5/t3; (umask 077; $T3 auth session issue --ttl 5m --label diag-969 --json > /tmp/diag969.json) 2>&1 | head -3'
  local mode
  for mode in default acceptEdits bypassPermissions plan none; do
    gate_bash "$worker_command" "$mode"
    denied || { echo "mode: $mode" >&2; return 1; }
  done
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$output")" == *"t3 auth"* ]]
}

@test "t3 auth is denied however the binary or subcommand is reached" {
  local cmd
  for cmd in \
    'T3=t3; $T3 auth session issue' \
    'T3=t3; "$T3" auth session issue' \
    'T3=t3; ${T3} auth session issue' \
    'T3=t3; "${T3}" auth session issue' \
    'T3=t3; ${T3:-t3} auth session issue' \
    'T3=t3; $T3 --json auth session issue' \
    '$(command -v t3) auth session issue' \
    '`which t3` auth session issue' \
    'A=auth; t3 $A session issue' \
    't3 --json auth session issue' \
    't3 --env prod auth session issue' \
    'env T3_HOME=/x t3 auth session issue' \
    'sudo -u srvr t3 auth session issue' \
    'npx t3 auth session issue' \
    'npx -y t3@latest auth session issue' \
    'pnpm exec t3 auth session issue' \
    'pnpm dlx t3 auth session issue' \
    'cd /tmp && t3 auth session issue' \
    'true; t3 auth session issue' \
    'false || t3 auth session issue' \
    'echo go | t3 auth session issue' \
    '(t3 auth session issue)' \
    '{ t3 auth session issue; }' \
    'sh -c "$T3 auth session issue"' \
    'T3=t3 bash -c '"'"'$T3 auth session issue'"'"'' \
    'eval "$T3 auth session issue"' \
    'ssh labbox t3 auth session issue' \
    '~/.t3/runtime/versions/0.1.5/t3 auth session revoke abc' \
    '~/.t3/runtime/versions/*/t3 auth session issue' \
    "t'3' auth session issue" \
    'exec t3 auth session issue' \
    'nohup t3 auth session issue' \
    'timeout 5 t3 auth session issue' \
    'xargs t3 auth session issue'; do
    gate_bash "$cmd" bypassPermissions
    denied || { echo "case: $cmd" >&2; return 1; }
  done
}

@test "text that only mentions t3 auth is left alone" {
  local cmd
  for cmd in \
    'echo "t3 auth is denied"' \
    'echo t3 auth' \
    'grep -rn "t3 auth" hooks' \
    'git commit -m "deny t3 auth"' \
    'gh issue comment 972 --body "t3 auth session issue"' \
    'gh auth status' \
    'T3=t3; $T3 project list' \
    'cat <<EOF
t3 auth session issue
EOF'; do
    gate_bash "$cmd" bypassPermissions
    passed || { echo "case: $cmd" >&2; return 1; }
  done
}

@test "other t3 commands pass" {
  gate_bash "t3 project list"
  passed
  gate_bash "t3 --version"
  passed
}

# --- git pushes to deploy -----------------------------------------------------

@test "every refspec shape that lands on deploy is gated" {
  local cmd
  for cmd in \
    "git push origin deploy" \
    "git push origin +main:deploy" \
    "git push origin HEAD:refs/heads/deploy" \
    "git push --force origin abc:deploy" \
    "git push origin --delete deploy" \
    "git push origin :deploy" \
    "git -C /tmp/x push origin abc:deploy" \
    "git push --mirror origin" \
    "git push --all origin" \
    "cd ~/repos/gadget && git fetch && git push origin \$(git rev-parse origin/main):deploy"; do
    gate_bash "$cmd"
    asked || { echo "not gated: $cmd"; return 1; }
  done
}

@test "pushes that only mention deploy in a branch name pass" {
  local cmd
  for cmd in \
    "git push origin feature/598-deploy-branch-pilot" \
    "git push origin deploy-fix:deploy-fix" \
    "git push origin deploy:main" \
    "git push origin refs/heads/deploy-preview" \
    "git log origin/deploy..origin/main"; do
    gate_bash "$cmd"
    passed || { echo "gated: $cmd"; return 1; }
  done
}

@test "a bare git push is gated on the deploy branch and passes on another branch" {
  git -C "$WORK" init -q -b deploy
  gate_bash "git push" default "$WORK"
  asked
  gate_bash "git push origin HEAD" default "$WORK"
  asked
  git -C "$WORK" checkout -q -b feature/x
  gate_bash "git push" default "$WORK"
  passed
}

@test "gh api writes to refs/heads/deploy are gated" {
  gate_bash "gh api -X PATCH repos/acme/gadget/git/refs/heads/deploy -f sha=abc"
  asked
  gate_bash "gh api repos/acme/gadget/git/refs -f ref=refs/heads/deploy -f sha=abc"
  asked
}

@test "a GET of the deploy ref passes in every read shape" {
  local cmd
  for cmd in \
    "gh api repos/acme/gadget/git/ref/heads/deploy --jq .object.sha" \
    "gh api -X GET repos/acme/gadget/git/ref/heads/deploy" \
    "gh api --method GET repos/acme/gadget/git/ref/heads/deploy" \
    "gh api -XGET repos/acme/gadget/git/ref/heads/deploy" \
    "sha=\$(gh api repos/acme/gadget/git/ref/heads/deploy --jq .object.sha)" \
    "bash -c 'gh api repos/acme/gadget/git/ref/heads/deploy --jq .object.sha'" \
    $'for i in 1 2; do\n  gh api repos/acme/gadget/git/ref/heads/deploy --jq .object.sha\ndone' \
    $'gh api repos/acme/gadget/actions/runs?branch=deploy\ngh api repos/acme/gadget/git/ref/heads/deploy'; do
    gate_bash "$cmd" bypassPermissions
    passed || { echo "gated: $cmd"; return 1; }
  done
}

@test "a write to the deploy ref is still refused in every write shape" {
  local cmd
  for cmd in \
    "gh api -X PATCH repos/acme/gadget/git/refs/heads/deploy" \
    "gh api -XPATCH repos/acme/gadget/git/refs/heads/deploy" \
    "gh api --method=DELETE repos/acme/gadget/git/refs/heads/deploy" \
    "gh api --method PUT repos/acme/gadget/git/refs/heads/deploy" \
    "gh api repos/acme/gadget/git/refs/heads/deploy -f sha=abc" \
    "gh api repos/acme/gadget/git/refs/heads/deploy -fsha=abc" \
    "gh api repos/acme/gadget/git/refs/heads/deploy -F sha=abc" \
    "gh api repos/acme/gadget/git/refs/heads/deploy --field sha=abc" \
    "gh api repos/acme/gadget/git/refs/heads/deploy --raw-field sha=abc" \
    "gh api repos/acme/gadget/git/refs/heads/deploy --input body.json" \
    "gh api -X GET repos/acme/gadget/git/refs/heads/deploy -f sha=abc" \
    "bash -c 'gh api -X POST repos/acme/gadget/git/refs/heads/deploy'" \
    "M=PATCH; gh api -X \"\$M\" repos/acme/gadget/git/refs/heads/deploy"; do
    gate_bash "$cmd" bypassPermissions
    denied || { echo "not denied: $cmd"; return 1; }
  done
}

@test "a deploy-workflow dispatch is gated" {
  gate_bash "gh workflow run deploy-reader-api.yml --ref deploy -R acme/gadget"
  asked
}

@test "the gate is owner-agnostic: a deploy write or dispatch on a repo under another owner is gated too" {
  gate_bash "gh api -X PATCH repos/acme-hl/gadget/git/refs/heads/deploy -f sha=abc"
  asked
  gate_bash "gh workflow run deploy-reader-api.yml --ref deploy -R acme-hl/gadget"
  asked
}

@test "a push in a heredoc fed to gh or cat, or in a quoted argument of gh or git commit, is data and passes" {
  gate_bash "gh issue comment 1 --body-file - <<'EOF'
Run: git push origin abc:deploy
EOF"
  passed
  gate_bash "cat > /tmp/runbook.md <<'EOF'
git push origin abc:deploy
EOF"
  passed
  gate_bash "gh pr comment 5 --body 'then git push origin abc:deploy'"
  passed
  gate_bash "git commit -m 'document git push origin abc:deploy'"
  passed
}

@test "a push in a heredoc fed to a shell is gated" {
  gate_bash "bash <<'EOF'
git push origin abc:deploy
EOF"
  asked
}

# --- gadget manual deploy paths ----------------------------------------------

@test "the promote script is gated" {
  gate_bash "scripts/promote.sh 1a2b3c4"
  asked
  gate_bash "bash scripts/promote.sh 1a2b3c4"
  asked
  gate_bash "promote 1a2b3c4"
  asked
}

@test "gadget deploy.sh is gated for every app, and deploy.sh verify is a read-only check that passes" {
  local app
  for app in shell knowledge stockade reader-api; do
    gate_bash "./deploy.sh $app"
    asked || { echo "not gated: $app"; return 1; }
  done
  gate_bash "bash ~/repos/gadget/deploy.sh shell"
  asked
  gate_bash "./deploy.sh verify shell"
  passed
  gate_bash "bash deploy.sh verify knowledge-subdomain"
  passed
}

@test "wrangler deploys are gated however wrangler is launched" {
  local cmd
  for cmd in \
    "wrangler deploy" \
    "wrangler pages deploy apps/shell/dist --project-name gadget --branch main" \
    "npx wrangler deploy" \
    "npx -y wrangler@3 pages deploy dist" \
    "pnpm exec wrangler deploy" \
    "pnpm --filter @gadget/reader-api exec wrangler deploy" \
    "cd workers/reader-api && wrangler deploy" \
    "wrangler versions deploy" \
    "wrangler rollback" \
    "wrangler secret put API_KEY" \
    "wrangler d1 execute db --remote --command 'select 1'" \
    "wrangler d1 migrations apply db --remote"; do
    gate_bash "$cmd"
    asked || { echo "not gated: $cmd"; return 1; }
  done
}

@test "local wrangler commands pass" {
  local cmd
  for cmd in \
    "wrangler dev" \
    "pnpm exec wrangler whoami" \
    "wrangler d1 migrations apply db --local" \
    "wrangler pages deployment list --project-name gadget"; do
    gate_bash "$cmd"
    passed || { echo "gated: $cmd"; return 1; }
  done
}

@test "supabase production writes are gated, local ones pass" {
  gate_bash "supabase db push"
  asked
  gate_bash "pnpm dlx supabase functions deploy hello"
  asked
  gate_bash "supabase secrets set FOO=bar"
  asked
  gate_bash "supabase start"
  passed
  gate_bash "supabase db diff"
  passed
}

# --- MCP tools that write to production ---------------------------------------

@test "supabase MCP SQL and deploy tools are gated" {
  local tool
  for tool in mcp__supabase__execute_sql mcp__supabase__apply_migration \
    mcp__claude_ai_Supabase__deploy_edge_function; do
    gate_tool "$tool" '{"query":"select 1"}'
    asked || { echo "not gated: $tool"; return 1; }
  done
}

@test "cloudflare MCP writes and D1 queries are gated, reads pass" {
  gate_tool mcp__claude_ai_Cloudflare_Developer_Platform__d1_database_query '{"sql":"select 1"}'
  asked
  gate_tool mcp__claude_ai_Cloudflare_Developer_Platform__kv_namespace_delete '{}'
  asked
  gate_tool mcp__claude_ai_Cloudflare_Developer_Platform__r2_bucket_create '{}' bypassPermissions
  denied
  gate_tool mcp__claude_ai_Cloudflare_Developer_Platform__workers_list '{}'
  passed
  gate_tool mcp__claude_ai_Cloudflare_Developer_Platform__search_cloudflare_documentation '{}'
  passed
}

@test "unrelated MCP tools pass" {
  gate_tool mcp__t3-code__t3_pending_request_respond '{}'
  passed
  gate_tool mcp__notice-board__board_post '{}'
  passed
}

# --- the gate protects itself ------------------------------------------

@test "editing the installed gate copy is gated" {
  gate_tool Edit "$(jq -nc --arg p "$HOME/.local/lib/argus-deploy-gate/deploy-gate.py" '{file_path:$p}')"
  asked
  gate_tool Write "$(jq -nc --arg p "$HOME/.local/lib/argus-deploy-gate/deploy-gate.py" '{file_path:$p}')" bypassPermissions
  denied
}

@test "editing the live settings.json or Antigravity hooks.json is gated, the repo copy is not" {
  gate_tool Edit "$(jq -nc --arg p "$HOME/.claude/settings.json" '{file_path:$p}')"
  asked
  gate_tool Edit "$(jq -nc --arg p "$HOME/.gemini/config/hooks.json" '{file_path:$p}')"
  asked
  gate_tool Write "$(jq -nc --arg p "$HOME/aquila/.agents/hooks.json" '{file_path:$p}')" bypassPermissions
  denied
  gate_tool Edit '{"file_path":"/tmp/widgets/envs/wsl2/settings.json"}'
  passed
}

@test "a shell write to the installed gate copy or running its installer is gated" {
  gate_bash "rm ~/.local/lib/argus-deploy-gate/deploy-gate.py"
  asked
  gate_bash "chmod u+w \$HOME/.local/lib/argus-deploy-gate/deploy-gate.py"
  asked
  gate_bash "bash scripts/install-deploy-gate.sh"
  asked
  gate_bash "bash scripts/install-deploy-gate.sh --check"
  passed
}

@test "ordinary file edits pass" {
  gate_tool Edit '{"file_path":"/tmp/src/app.ts"}'
  passed
  gate_tool Read '{"file_path":"/tmp/deploy.sh"}'
  passed
}

# Reading or grepping a deploy script is not running it.
@test "read-only commands that name promote.sh or deploy.sh pass the gate in every mode" {
  local command mode
  for mode in default bypassPermissions; do
    for command in \
      'grep -n -i "release|semantic" scripts/promote.sh CONTRIBUTING.md README.md docs/decisions/adr-004-promotion-approval-covers-manifest-deploys.md' \
      'sed -n 1,40p .github/workflows/deploy.yml docs/deploy-branch.md scripts/install.sh | head -50' \
      'cat scripts/promote.sh' \
      'head -20 scripts/deploy.sh' \
      'rg -n verify scripts/promote.sh scripts/deploy.sh' \
      'less scripts/promote.sh' \
      'wc -l scripts/promote.sh' \
      'git diff scripts/promote.sh' \
      'shellcheck scripts/promote.sh'; do
      gate_bash "$command" "$mode"
      passed || { echo "gated in $mode: $command"; return 1; }
    done
  done
}

@test "running promote.sh or deploy.sh is still gated" {
  local command
  for command in 'bash scripts/promote.sh abc1234' './scripts/deploy.sh' 'sh scripts/promote.sh abc1234'; do
    gate_bash "$command"
    asked || { echo "not asked: $command"; return 1; }
    gate_bash "$command" bypassPermissions
    denied || { echo "not denied: $command"; return 1; }
  done
}

# Backticks and $( inside single quotes are literal text.
@test "the script name in backticks or \$( inside single quotes passes in every mode" {
  local mode command
  for mode in default acceptEdits plan auto bypassPermissions; do
    for command in \
      "sed -i 's/old/see \`scripts/deploy.sh\` first/' notes.md" \
      "git commit -m 'docs: mention \`bash scripts/promote.sh abc1234\` in the runbook'" \
      "echo 'run \$(bash scripts/deploy.sh) later'" \
      "printf '%s\n' '\`./scripts/deploy.sh\`' 'second \`bash scripts/promote.sh x\`'"; do
      gate_bash "$command" "$mode"
      passed || { echo "gated in $mode: $command"; return 1; }
    done
  done
}

@test "an unquoted or double-quoted substitution still runs its inner command and is gated" {
  local command
  for command in \
    'echo `bash scripts/promote.sh abc1234`' \
    'echo "`bash scripts/promote.sh abc1234`"' \
    'echo "$(bash scripts/promote.sh abc1234)"' \
    'echo $(bash scripts/promote.sh abc1234)' \
    "echo \"it's \`bash scripts/promote.sh abc1234\`\"" \
    "echo 'safe' \"\`bash scripts/promote.sh abc1234\`\"" \
    'echo \'"'"'`bash scripts/promote.sh abc1234`'; do
    gate_bash "$command"
    asked || { echo "not asked: $command"; return 1; }
    gate_bash "$command" bypassPermissions
    denied || { echo "not denied: $command"; return 1; }
  done
}

@test "a lone apostrophe with no closing quote does not hide a substitution" {
  gate_bash "echo don't \`bash scripts/promote.sh abc1234\`"
  asked
  gate_bash "echo don't \`bash scripts/promote.sh abc1234\`" bypassPermissions
  denied
}

# A tool reached through a shell variable is still that tool.
@test "a wrangler secret write through a shell variable is gated in every mode" {
  local command mode
  for command in \
    'W="npx -y wrangler@4"
bws secret get abc | jq -r .value | $W secret put CF_ACCESS_CLIENT_ID --name jobs-api' \
    'W="npx wrangler"; $W secret put X' \
    'W="npx wrangler"; ${W} secret put X' \
    'W="npx wrangler"; "$W" secret put X' \
    'W="npx wrangler"; ${W} deploy' \
    "W='wrangler'
\$W secret bulk secrets.json" \
    'export W="npx wrangler"; sudo $W deploy' \
    'W="pnpm exec wrangler"; $W rollback' \
    'W=npx; $W wrangler secret put X' \
    'W="npx wrangler"; bash -c "$W secret put X"' \
    'W="npx wrangler"; eval "$W secret put X"' \
    'W=$(command -v wrangler); $W secret put X' \
    '$(command -v wrangler) secret put X' \
    '$WRANGLER_BIN secret put X; echo wrangler' \
    'W="npx wrangler"
bash <<'"'"'EOF'"'"'
$W secret put X
EOF' \
    'S="npx supabase"; $S db push'; do
    for mode in default auto bypassPermissions; do
      gate_bash "$command" "$mode"
      if [ "$mode" = default ]; then asked; else denied; fi || { echo "not gated in $mode: $command"; return 1; }
    done
  done
}

@test "a variable that holds a local or unrelated command passes" {
  local command
  for command in \
    'W="npx wrangler"; $W dev' \
    'W="npx wrangler"; $W secret list' \
    'W="npx wrangler"; ${W} whoami' \
    'W="wrangler"; $W d1 migrations apply db --local' \
    'E=vim; $E notes.md' \
    'EDITOR=nano; $EDITOR deploy.md' \
    '$EDITOR deploy' \
    'S="npx supabase"; $S db diff' \
    'echo "wrangler secret put X"' \
    'W="npx wrangler"; echo $W secret put X'; do
    gate_bash "$command" auto
    passed || { echo "gated: $command"; return 1; }
  done
}

@test "text that only mentions wrangler secret passes, even inside a shell heredoc" {
  local command
  for command in \
    "gh issue comment 5 --body-file - <<'EOF'
ran
wrangler secret put CF_ACCESS_CLIENT_ID --name jobs-api
EOF" \
    "bash <<'EOF'
gh issue comment 5 -R acme/widgets --body-file - <<'BODY'
wrangler secret put X
npx wrangler deploy
BODY
EOF" \
    "bash <<'EOF'
cat > /tmp/note.md <<'BODY'
wrangler secret put X
BODY
gh issue comment 5 --body-file /tmp/note.md
EOF" \
    "bash <<'EOF'
body=\$(cat <<'BODY'
wrangler secret put X
BODY
)
gh issue comment 5 --body \"\$body\"
EOF" \
    "bash ~/.claude/hooks/gh-loop.sh issue comment 5 -R acme/widgets --body-file - <<'EOF'
wrangler secret put X
EOF" \
    "scripts/post-comment.sh --body-file - <<'EOF'
wrangler secret put X
EOF" \
    "curl -sS --data-binary @- https://example.test/hook <<'EOF'
wrangler secret put X
EOF"; do
    gate_bash "$command" auto
    passed || { echo "gated: $command"; return 1; }
  done
}

@test "a nested data heredoc does not hide a real command in the shell heredoc around it" {
  gate_bash "bash <<'EOF'
cat <<'BODY'
only text
BODY
npx wrangler secret put X
EOF" auto
  denied
  gate_bash "bash <<'EOF'
gh issue comment 5 --body-file - <<'BODY'
only text
BODY
git push origin abc:deploy
EOF"
  asked
}

# --- git add / git commit that only name a script (deanjstone-hl/config#2656) ---

# refused <command>: asks in default mode and denies in bypassPermissions
refused() {
  gate_bash "$1"
  asked || { echo "not asked: $1"; return 1; }
  gate_bash "$1" bypassPermissions
  denied || { echo "not denied: $1"; return 1; }
}

@test "a multi-line git add or commit that names deploy.sh passes in every mode" {
  local command mode
  for command in \
    $'git commit -m "fix: thing\n\ndeploy.sh now exits non-zero"' \
    $'git commit -m \'fix: thing\n\ndeploy.sh now exits non-zero\'' \
    $'git commit -m "fix: say \\"why\\"\ndeploy.sh"' \
    $'git add \\\n  deploy.sh' \
    $'git add scripts/install.sh \\\n  deploy.sh\ngit commit -m "fix: a\n\ndeploy.sh b"' \
    $'cd /tmp && git add deploy.sh && git commit -m "fix: a\ndeploy.sh b"' \
    $'git -C /tmp add deploy.sh; git -C /tmp commit -am "fix: a\npromote.sh b"'; do
    for mode in default bypassPermissions none; do
      gate_bash "$command" "$mode"
      passed || { echo "gated in $mode: $command"; return 1; }
    done
  done
}

@test "a multi-line commit message does not hide a command chained, piped or redirected around it" {
  local command
  for command in \
    'git add deploy.sh && ./deploy.sh' \
    'git add deploy.sh; ./deploy.sh' \
    'git add deploy.sh || ./deploy.sh' \
    'git add deploy.sh & ./deploy.sh' \
    'git add deploy.sh | ./deploy.sh' \
    $'git add deploy.sh\n./deploy.sh' \
    $'git commit -m \'a\ndeploy.sh\' && ./deploy.sh' \
    $'git commit -m "a\ndeploy.sh"; ./deploy.sh' \
    $'git commit -m "a\\"\nb"\n./deploy.sh' \
    $'git commit -m "a\ndeploy.sh" | ./deploy.sh' \
    $'git commit -m "a\ndeploy.sh" > >(./deploy.sh)' \
    $'git commit -m "a\ndeploy.sh" -F <(./deploy.sh)' \
    $'git add x < <(./deploy.sh)' \
    $'git add \\\\\ndeploy.sh' \
    $'git add x # \\\ndeploy.sh' \
    $'git add \\\n  x\n./deploy.sh'; do
    refused "$command" || return 1
  done
}

@test "a substitution or backticks in a git argument or commit message is still run and gated" {
  local command
  for command in \
    'git add $(./deploy.sh)' \
    'git commit -m "x $(./deploy.sh)"' \
    'git commit -m "x `./deploy.sh`"' \
    $'git commit -m "a\n$(./deploy.sh)"' \
    $'git commit -m "a\n`./deploy.sh`"' \
    $'git commit -m "a\ndeploy.sh" -m $(./deploy.sh)'; do
    refused "$command" || return 1
  done
}

@test "a script handed to git to run, by config, rebase or environment, is gated" {
  local command
  for command in \
    "git -c alias.x='!./deploy.sh' x" \
    'git -c core.pager=./deploy.sh log' \
    'git -c core.editor=./deploy.sh commit' \
    'git -c core.hooksPath=./deploy.sh commit -m x' \
    'git -c core.sshCommand=./deploy.sh fetch' \
    'git rebase -x ./deploy.sh main' \
    'git rebase --exec=./deploy.sh main' \
    'git rebase -i --exec ./deploy.sh main' \
    'GIT_EDITOR=./deploy.sh git commit' \
    'env GIT_SEQUENCE_EDITOR=./deploy.sh git rebase -i main' \
    'GIT_SSH_COMMAND=./deploy.sh git fetch'; do
    refused "$command" || return 1
  done
}

@test "ordinary git config, rebase exec and editor settings pass" {
  local command
  for command in \
    'git -c core.pager=cat log --oneline' \
    "git -c alias.st='status -sb' st" \
    'git -c user.name=x commit -m "deploy.sh: fix"' \
    'git rebase -x "bats tests/deploy_gate.bats" origin/main' \
    'GIT_EDITOR=true git rebase --continue'; do
    gate_bash "$command" bypassPermissions
    passed || { echo "gated: $command"; return 1; }
  done
}
