#!/usr/bin/env bash
# One-command install for Linux and WSL2 (Ubuntu/Debian): install the tools the README needs,
# including the pinned gitleaks, onto PATH. Re-running is safe.
#
#   bash scripts/install.sh
#   bash scripts/install.sh --help
set -euo pipefail

GITLEAKS_VERSION="8.30.1"
GITLEAKS_SHA256="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"
GITLEAKS_BIN_DIR="${GITLEAKS_BIN_DIR:-/usr/local/bin}"

usage() {
  cat <<'EOF'
usage: bash scripts/install.sh [--help]

Installs git, python3, jq, bats, curl, ca-certificates, gh (when apt has it) and the pinned
gitleaks onto PATH. Needs apt-get on Ubuntu or Debian, and root or sudo.
EOF
}

case "${1:-}" in
  "") ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "install: unknown option: $1" >&2
    usage >&2
    exit 2
    ;;
esac

if ! command -v apt-get >/dev/null 2>&1; then
  echo "install: apt-get is required (Ubuntu or Debian on Linux or WSL2)" >&2
  exit 1
fi

if [ "$(id -u)" -eq 0 ]; then
  SUDO=()
elif command -v sudo >/dev/null 2>&1; then
  SUDO=(sudo)
else
  echo "install: need root or sudo to install packages" >&2
  exit 1
fi

"${SUDO[@]}" apt-get update
packages=(git python3 jq bats curl ca-certificates)
if apt-cache show gh >/dev/null 2>&1; then
  packages+=(gh)
else
  echo "install: note: apt has no gh package; install GitHub CLI from https://cli.github.com to use the guards that call gh at run time" >&2
fi
"${SUDO[@]}" apt-get install --yes --no-install-recommends "${packages[@]}"

if ! command -v gitleaks >/dev/null 2>&1 || [ "$(gitleaks version 2>/dev/null || true)" != "$GITLEAKS_VERSION" ]; then
  case "$(uname -m)" in
    x86_64 | amd64)
      asset="linux_x64"
      ;;
    *)
      echo "install: the pinned gitleaks ${GITLEAKS_VERSION} is wired for x86_64; install it from https://github.com/gitleaks/gitleaks/releases/tag/v${GITLEAKS_VERSION}" >&2
      exit 1
      ;;
  esac
  workdir="$(mktemp -d)"
  trap 'rm -f "$workdir/gitleaks" "$workdir/gitleaks.tar.gz"; rmdir "$workdir" 2>/dev/null || true' EXIT
  curl --fail --silent --show-error --location --retry 4 --retry-delay 5 \
    --output "$workdir/gitleaks.tar.gz" \
    "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${asset}.tar.gz"
  echo "${GITLEAKS_SHA256}  $workdir/gitleaks.tar.gz" | sha256sum --check -
  tar -xzf "$workdir/gitleaks.tar.gz" -C "$workdir" --no-same-owner gitleaks
  if [ -w "$GITLEAKS_BIN_DIR" ]; then
    install -m 0755 "$workdir/gitleaks" "$GITLEAKS_BIN_DIR/gitleaks"
  else
    "${SUDO[@]}" install -m 0755 "$workdir/gitleaks" "$GITLEAKS_BIN_DIR/gitleaks"
  fi
fi

for tool in git python3 jq bats gitleaks; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "install: $tool is missing from PATH" >&2
    exit 1
  fi
done
if [ "$(gitleaks version)" != "$GITLEAKS_VERSION" ]; then
  echo "install: gitleaks $(gitleaks version) is on PATH, expected ${GITLEAKS_VERSION} in ${GITLEAKS_BIN_DIR}" >&2
  exit 1
fi

printf 'install: git %s, python3 %s, jq %s, bats %s, gitleaks %s\n' \
  "$(git --version | sed 's/^git version //')" \
  "$(python3 --version | sed 's/^Python //')" \
  "$(jq --version | sed 's/^jq-//')" \
  "$(bats --version | sed 's/^Bats //')" \
  "$(gitleaks version)"
if command -v gh >/dev/null 2>&1; then
  printf 'install: gh %s\n' "$(gh --version | head -n 1 | awk '{print $3}')"
fi
