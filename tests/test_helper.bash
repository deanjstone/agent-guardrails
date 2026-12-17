# Shared setup for the bats tests. Isolates HOME per test so a hook or script that writes under
# $HOME never touches the real one.

setup_fake_home() {
  FAKE_HOME="$(mktemp -d)"
  export HOME="$FAKE_HOME"
}

teardown_fake_home() {
  [[ -n "${FAKE_HOME:-}" && -d "$FAKE_HOME" ]] || return 0
  local attempts=0
  while ((attempts < 10)); do
    rm -rf "$FAKE_HOME" 2>/dev/null && [[ ! -e "$FAKE_HOME" ]] && return 0
    attempts=$((attempts + 1))
    sleep 0.2
  done
  rm -rf "$FAKE_HOME"
}

repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd
}
