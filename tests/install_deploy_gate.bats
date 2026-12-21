load test_helper.bash

# scripts/install-deploy-gate.sh: installs the deploy gate as a read-only copy
# outside every checkout. Running it for real is a
# gated deploy, so these tests only ever install into a fake HOME.

setup() {
  REPO_ROOT="$(repo_root)"
  INSTALLER="$REPO_ROOT/scripts/install-deploy-gate.sh"
  setup_fake_home
  SOURCE_DIR="$(mktemp -d)"
  cp "$REPO_ROOT/hooks/deploy-gate.py" "$SOURCE_DIR/deploy-gate.py"
  cp "$REPO_ROOT/hooks/hook_log.py" "$SOURCE_DIR/hook_log.py"
  export DEPLOY_GATE_SOURCE="$SOURCE_DIR/deploy-gate.py"
  DEST="$HOME/.local/lib/argus-deploy-gate/deploy-gate.py"
  LOG_DEST="$HOME/.local/lib/argus-deploy-gate/hook_log.py"
}

teardown() {
  rm -rf "$SOURCE_DIR"
  teardown_fake_home
}

@test "install writes a read-only real file identical to the source" {
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [ -f "$DEST" ]
  [ ! -L "$DEST" ]
  cmp -s "$DEST" "$DEPLOY_GATE_SOURCE"
  [ "$(stat -c '%a' "$DEST")" = "444" ]
  [ -f "$LOG_DEST" ]
  [ ! -L "$LOG_DEST" ]
  cmp -s "$LOG_DEST" "$SOURCE_DIR/hook_log.py"
  [ "$(stat -c '%a' "$LOG_DEST")" = "444" ]
  [[ "$output" == *"/usr/bin/python3 $DEST"* ]]
}

@test "the installed copy runs as a hook" {
  bash "$INSTALLER"
  run python3 "$DEST" <<< '{"tool_name":"Bash","permission_mode":"default","tool_input":{"command":"git push origin a:deploy"}}'
  [ "$status" -eq 0 ]
  [[ "$output" == *'"permissionDecision": "ask"'* ]]
}

@test "--check fails before install, passes after, and reports a stale copy after the source changes" {
  run bash "$INSTALLER" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"not installed"* ]]
  bash "$INSTALLER"
  run bash "$INSTALLER" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"matches"* ]]
  echo "# changed" >> "$DEPLOY_GATE_SOURCE"
  run bash "$INSTALLER" --check
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale"* ]]
}

@test "re-installing replaces a read-only copy" {
  bash "$INSTALLER"
  echo "# changed" >> "$DEPLOY_GATE_SOURCE"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  cmp -s "$DEST" "$DEPLOY_GATE_SOURCE"
  [ "$(stat -c '%a' "$DEST")" = "444" ]
}

@test "a symlink at the destination is replaced by a real file" {
  mkdir -p "$(dirname "$DEST")"
  ln -s "$DEPLOY_GATE_SOURCE" "$DEST"
  run bash "$INSTALLER"
  [ "$status" -eq 0 ]
  [ ! -L "$DEST" ]
  cmp -s "$DEST" "$DEPLOY_GATE_SOURCE"
}

@test "--dry-run writes nothing" {
  run bash "$INSTALLER" --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$DEST" ]
  [[ "$output" == *"would install"* ]]
}

@test "an unknown argument fails" {
  run bash "$INSTALLER" --bogus
  [ "$status" -eq 2 ]
}
