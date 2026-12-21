#!/usr/bin/env bash
# The scrub gate for a public tree:
# gitleaks' default rules plus the personal-data rules in scripts/public-safe.gitleaks.toml
# (tailnet and LAN addresses, tailnet hostnames, email addresses, AU mobile numbers, Cloudflare ids
# and UUIDs).
#
#   bash scripts/scrub-scan.sh [--repo <dir>] [--config <file>]
#       scan tracked and new files as they are on disk (no node_modules, dist or ignored files)
#   bash scripts/scrub-scan.sh --head [--repo <dir>] [--config <file>]
#       scan tracked files at HEAD (git archive)
#   bash scripts/scrub-scan.sh <dir> [--config <file>]
#       scan that directory as it is
#   bash scripts/scrub-scan.sh --file <file> [--config <file>]
#       scan a single file (default config: shared public-safe.gitleaks.toml)
#   bash scripts/scrub-scan.sh --pre-push [remote] [url]
#       git pre-push hook mode: reads pushed refs on stdin and scans each pushed commit tree
#   bash scripts/scrub-scan.sh --install-hook [repo-dir]
#       install this script as the git pre-push hook in [repo-dir] (default: current git repo)
#
# Prints `scrub-scan: pass (0 findings)` or `scrub-scan: FAIL: N finding(s)`, then one line per
# finding with rule, file and line. Every value is redacted (--redact=100): this never prints
# one. Needs gitleaks and jq on PATH.
set -euo pipefail

script_path="$(readlink -f "${BASH_SOURCE[0]}")"
script_root="$(cd "$(dirname "$script_path")/.." && pwd)"
shared_config="$script_root/scripts/public-safe.gitleaks.toml"
# shellcheck source=/dev/null
[ ! -f "$script_root/scripts/hook-log.sh" ] || source "$script_root/scripts/hook-log.sh"
if ! declare -F hook_log_decision >/dev/null 2>&1; then hook_log_decision() { :; }; fi
if ! declare -F hook_log_now_ms >/dev/null 2>&1; then hook_log_now_ms() { python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo 0; }; fi
SCRUB_SCAN_START_MS=$(hook_log_now_ms 2>/dev/null || echo 0)

# Non-interactive hooks (git, Claude Code PreToolUse) may not have ~/.local/bin on PATH.
if [ -n "${HOME:-}" ] && [ -d "$HOME/.local/bin" ]; then
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) PATH="$PATH:$HOME/.local/bin" ;;
  esac
fi

usage() {
  hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "usage_error" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
  echo "usage: $0 [--head | --file <path> | --pre-push [remote url] | --install-hook [repo-dir] | <dir>] [--repo <dir>] [--config <file>]" >&2
  exit 2
}

mode=""
target=""
repo_arg=""
config_arg=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --head)
      [ -z "$mode" ] || usage
      mode="head"
      shift
      ;;
    --file)
      [ -z "$mode" ] && [ "$#" -ge 2 ] || usage
      mode="file"
      target="$2"
      shift 2
      ;;
    --pre-push)
      [ -z "$mode" ] || usage
      mode="pre-push"
      shift
      # Git passes optional <remote-name> <remote-url>; ignore trailing positional args.
      break
      ;;
    --install-hook)
      [ -z "$mode" ] || usage
      mode="install-hook"
      shift
      if [ "$#" -ge 1 ] && [[ "$1" != -* ]]; then
        target="$1"
        shift
      fi
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage
      repo_arg="$2"
      shift 2
      ;;
    --config)
      [ "$#" -ge 2 ] || usage
      config_arg="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    -*)
      usage
      ;;
    *)
      [ -z "$mode" ] && [ -z "$target" ] || usage
      mode="dir"
      target="$1"
      shift
      ;;
  esac
done

[ -n "$mode" ] || mode="tree"

if [ "$mode" = "install-hook" ]; then
  hook_repo="${target:-${repo_arg:-$PWD}}"
  git_common_dir="$(git -C "$hook_repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || {
    hook_log_decision "scrub-scan" "install-hook" "error" "not_a_repo" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
    echo "scrub-scan: $hook_repo is not a git repository" >&2
    exit 2
  }
  hooks_dir="$git_common_dir/hooks"
  hook_file="$hooks_dir/pre-push"
  marker="# installed by scrub-scan.sh"
  if [ -e "$hook_file" ] && ! grep -qF "$marker" "$hook_file"; then
    hook_log_decision "scrub-scan" "install-hook" "block" "hook_exists" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
    echo "scrub-scan: refusing to overwrite existing pre-push hook at $hook_file (add '$script_path --pre-push \"\$@\"' to it manually)" >&2
    exit 2
  fi
  mkdir -p "$hooks_dir"
  cat > "$hook_file" <<EOF
#!/usr/bin/env bash
$marker
set -euo pipefail
exec bash "$script_path" --pre-push "\$@"
EOF
  chmod +x "$hook_file"
  echo "scrub-scan: installed pre-push hook at $hook_file"
  hook_log_decision "scrub-scan" "install-hook" "allow" "installed" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
  exit 0
fi

command -v gitleaks > /dev/null || { hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "missing_gitleaks" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true; echo "scrub-scan: gitleaks is not on PATH" >&2; exit 2; }
command -v jq > /dev/null || { hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "missing_jq" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true; echo "scrub-scan: jq is not on PATH" >&2; exit 2; }

tmp_dirs=()
tmp_files=()
cleanup() {
  local d f
  for d in "${tmp_dirs[@]}"; do [ -z "$d" ] || rm -rf "$d"; done
  for f in "${tmp_files[@]}"; do [ -z "$f" ] || rm -f "$f"; done
}
trap cleanup EXIT

# resolve_config <repo-root> <default-shared-only>: sets CFG_PATH and CFG_CWD.
resolve_config() {
  local repo="$1" shared_only="$2"
  if [ -n "$config_arg" ]; then
    [ -f "$config_arg" ] || { hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "config_not_found" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true; echo "scrub-scan: config not found: $config_arg" >&2; exit 2; }
    CFG_CWD="$(cd "$(dirname "$config_arg")" && pwd)"
    CFG_PATH="$(basename "$config_arg")"
    return
  fi
  if [ "$shared_only" = "1" ]; then
    CFG_CWD="$script_root"
    CFG_PATH="$shared_config"
    return
  fi
  if [ -n "$repo" ] && [ -f "$repo/.gitleaks.toml" ]; then
    CFG_CWD="$repo"
    CFG_PATH=".gitleaks.toml"
  else
    CFG_CWD="$script_root"
    CFG_PATH="$shared_config"
  fi
}

# scan_dir <dir> <cfg-cwd> <cfg-path> [display-name]: runs gitleaks dir on <dir>.
scan_dir() {
  local scan_target="$1" cfg_cwd="$2" cfg_path="$3" display_name="${4:-}"
  local report exit_code count
  scan_target="$(builtin cd "$scan_target" && pwd)"
  report="$(mktemp)"
  tmp_files+=("$report")
  set +e
  (
    builtin cd "$cfg_cwd"
    gitleaks dir "$scan_target" --config "$cfg_path" --redact=100 --no-banner --log-level error \
      --report-format json --report-path "$report" --exit-code 1 > /dev/null 2>&1
  )
  exit_code=$?
  set -e
  if [ "$exit_code" -gt 1 ]; then
    hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "gitleaks_error" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
    echo "scrub-scan: gitleaks failed (exit $exit_code)" >&2
    exit 2
  fi
  if [ ! -s "$report" ]; then
    hook_log_decision "scrub-scan" "${mode:-unknown}" "error" "no_report" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
    echo "scrub-scan: gitleaks wrote no report (config or run failed)" >&2
    exit 2
  fi
  count="$(jq 'length' "$report")"
  if [ "$count" -eq 0 ]; then
    echo "scrub-scan: pass (0 findings)"
    hook_log_decision "scrub-scan" "${mode:-unknown}" "allow" "pass" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
    return 0
  fi
  echo "scrub-scan: FAIL: $count finding(s)"
  if [ -n "$display_name" ]; then
    jq -r --arg name "$display_name" '.[] | "  \(.RuleID)  \($name):\(.StartLine)"' "$report"
  else
    jq -r --arg base "$scan_target/" '.[] | "  \(.RuleID)  \(.File | ltrimstr($base)):\(.StartLine)"' "$report"
  fi
  hook_log_decision "scrub-scan" "${mode:-unknown}" "block" "findings" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
  return 1
}

case "$mode" in
  file)
    [ -f "$target" ] && [ -r "$target" ] || { hook_log_decision "scrub-scan" "file" "error" "unreadable_file" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true; echo "scrub-scan: $target is not a readable file" >&2; exit 2; }
    workdir="$(mktemp -d)"
    tmp_dirs+=("$workdir")
    cp -- "$target" "$workdir/body.txt"
    resolve_config "" 1
    scan_dir "$workdir" "$CFG_CWD" "$CFG_PATH" "$target"
    ;;
  dir)
    [ -d "$target" ] || { hook_log_decision "scrub-scan" "dir" "error" "not_a_directory" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true; echo "scrub-scan: $target is not a directory" >&2; exit 2; }
    resolve_config "${repo_arg:-$script_root}" 0
    scan_dir "$target" "$CFG_CWD" "$CFG_PATH"
    ;;
  head|tree)
    scan_repo="${repo_arg:-$script_root}"
    scan_repo="$(builtin cd "$scan_repo" && pwd)"
    workdir="$(mktemp -d)"
    tmp_dirs+=("$workdir")
    if [ "$mode" = "head" ]; then
      git -C "$scan_repo" archive HEAD | tar -x -C "$workdir"
    else
      # Tracked files and new ones not yet added (never an ignored file).
      git -C "$scan_repo" ls-files -z --cached --others --exclude-standard \
        | tar -C "$scan_repo" --null -T - -cf - 2> /dev/null \
        | tar -x -C "$workdir"
    fi
    resolve_config "$scan_repo" 0
    scan_dir "$workdir" "$CFG_CWD" "$CFG_PATH"
    ;;
  pre-push)
    scan_repo="${repo_arg:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
    scan_repo="$(builtin cd "$scan_repo" && pwd)"
    resolve_config "$scan_repo" 0
    zero_sha="0000000000000000000000000000000000000000"
    shas=()
    saw_ref=0
    if [ ! -t 0 ]; then
      while read -r _local_ref local_sha _remote_ref _remote_sha; do
        [ -n "${local_sha:-}" ] || continue
        saw_ref=1
        [ "$local_sha" != "$zero_sha" ] || continue
        shas+=("$local_sha")
      done
    fi
    if [ "$saw_ref" -eq 0 ]; then
      shas=("HEAD")
    fi
    if [ "${#shas[@]}" -eq 0 ]; then
      echo "scrub-scan: pass (0 findings)"
      hook_log_decision "scrub-scan" "pre-push" "allow" "no_refs" "${SCRUB_SCAN_START_MS:-0}" 2>/dev/null || true
      exit 0
    fi
    # Deduplicate SHAs while preserving order.
    seen_shas=" "
    for sha in "${shas[@]}"; do
      case "$seen_shas" in
        *" $sha "*) continue ;;
      esac
      seen_shas+="$sha "
      workdir="$(mktemp -d)"
      tmp_dirs+=("$workdir")
      git -C "$scan_repo" archive "$sha" | tar -x -C "$workdir"
      scan_dir "$workdir" "$CFG_CWD" "$CFG_PATH"
    done
    ;;
esac
