#!/usr/bin/env bats
# The shared scrub rules (scripts/public-safe.gitleaks.toml) hold the allowlists for the false
# positives that dominated the scan of 26 repos: a
# checksum or a lock-file hash is not a Cloudflare id, a systemd instance name is not an email,
# a test-fixture UUID is not a D1 id. Each class below is a line the rules allow; each real class
# is a value they still hit. The rules are run directly (gitleaks --config the shared file), as
# scripts/repo-readiness.sh point 5 runs them on a repo with no config of its own.
# Every value is built at run time so this file holds no private-looking value itself.

load test_helper.bash

setup() {
  REPO_ROOT="$(repo_root)"
  command -v gitleaks > /dev/null || skip "gitleaks is not installed"
  command -v jq > /dev/null || skip "jq is not installed"
  PLANT="$(mktemp -d)"
  REPORT="$(mktemp)"
}

teardown() {
  [ -z "${PLANT:-}" ] || rm -rf "$PLANT"
  [ -z "${REPORT:-}" ] || rm -f "$REPORT"
}

# put <path> <text>: write one file under the planted tree.
put() {
  mkdir -p "$(dirname "$PLANT/$1")"
  printf '%s\n' "$2" > "$PLANT/$1"
}

# rules: the rule ids the shared rules report on the planted tree, one per line.
rules() {
  gitleaks dir "$PLANT" --config "$REPO_ROOT/scripts/public-safe.gitleaks.toml" --redact=100 --no-banner \
    --log-level error --report-format json --report-path "$REPORT" --exit-code 0 > /dev/null 2>&1
  jq -r '.[].RuleID' "$REPORT" | sort -u
}

hex() { local out="" i; for ((i = 0; i < $1; i++)); do out+="$(printf '%x' $(((i * 7 + 3) % 16)))"; done; printf '%s' "$out"; }
uuid() { printf '%s-%s-%s-%s-%s' "$(hex 8)" "$(hex 4)" "$(hex 4)" "$(hex 4)" "$(hex 12)"; }

# ---- false positives: the line is allowed ---------------------------------------------------

@test "a content hash in a .lock file is not an id" {
  put scripts/ci/release-scripts.lock "shellcheck.sh $(hex 64)"
  put scripts/heavy-lock.lock "heavy-lock.sh $(hex 64)"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a content hash in a generated stamp or drift-canary baseline JSON is not an id" {
  put stamps/registry-output.json "{\"input\": {\"hash\": \"$(hex 64)\", \"files\": {\"registry.json\": \"$(hex 64)\"}}}"
  put scripts/drift-canary/upstream-baseline.json "{\"items\": {\"item\": \"$(hex 64)\"}}"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a SHA-256 pin on a line that names SHA256 or sha256 is not an id" {
  put scripts/install.sh "TOOL_SHA256=$(hex 64)"
  put fonts.json "{\"file\": \"a.woff2\", \"sha256\": \"$(hex 64)\"}"
  put install-ds-fonts.sh "echo \"$(hex 64)  font.woff2\" | sha256sum -c -  # sha256 of the font"
  put r/font-aspekta.json "{\"sha-256\": \"$(hex 32)\"}"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a UUID in a test fixture, a mock or an API example is not an id" {
  put src/__tests__/user.test.ts "const id = '$(uuid)'"
  put mocks/handlers.ts "{ id: \"$(uuid)\", name: 'x' }"
  put docs/api.md "GET /items/$(uuid)"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a systemd unit instance name is not an email" {
  put units.md "$(printf 'loop-wake@host.%s\n' timer service socket path mount target slice scope)"
  put install.sh "systemctl --user enable foo@bar.baz.timer"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "the git@github.com clone URL is not an email" {
  put README.md "git clone git@github.com:owner/repo.git"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "an upstream font AUTHORS file is not an email list" {
  local at="@" dot="."
  put fonts/AUTHORS.txt "Some Author <someone${at}foundry${dot}org>"
  put fonts/AUTHORS "Other Author <other${at}foundry${dot}org>"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "numbers in SVG path data are not a LAN address" {
  put icons.tsx '<path d="M12 .5C5 10.1.2.3c-3 192.168.1.1 7 172.16.3.4l10.20.30.40z" />'
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a 64-hex digest in the frontend cut's patch is not an id" {
  put cuts/frontend/edits.patch "+sha256 $(hex 64)"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a 64-hex content hash in skills-lock.json is not an id" {
  put skills-lock.json "{\"skills\": {\"ui\": {\"computedHash\": \"$(hex 64)\"}}}"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a 64-hex content hash in the memory sync's state file is not an id" {
  put .claude/mcp-memory/context-reconcile-state.json "{\"memories\": {\"note.md\": \"$(hex 64)\"}}"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "the invented tailnet name is not a finding" {
  local dot="."
  put app.ts "const host = 'invented-tailnet${dot}ts${dot}net'"
  [ -z "$(rules)" ] || { rules; return 1; }
}

# ---- real values: the rules still hit them ---------------------------------------------------

@test "a tailnet host is still a finding" {
  local dot="."
  put app.ts "const host = 'box${dot}tail1a2b3${dot}ts${dot}net'"
  [ "$(rules)" = "tailnet-hostname" ]
}

@test "a D1 id under database_id, in JSON or TOML, is still a finding" {
  put wrangler.jsonc "{ \"d1_databases\": [{ \"database_id\": \"$(uuid)\" }] }"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/wrangler.jsonc"
  put wrangler.toml "database_id = \"$(uuid)\""
  [ "$(rules)" = "cloudflare-id" ]
}

@test "an Access audience or account id under its key name is still a finding" {
  put access.jsonc "{ \"aud\": \"$(hex 64)\", \"account_id\": \"$(hex 32)\" }"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/access.jsonc"
  put policy.sh "AUD=$(hex 32)"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "a 32-character id with no checksum on the line is still a finding outside a lock file" {
  put notes.md "zone $(hex 32)"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the frontend patch allowance is one length and one path: a 64-hex value elsewhere, or a 32-hex value in the patch, is still a finding" {
  put docs/notes.md "zone $(hex 64)"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/docs/notes.md"
  put cuts/frontend/edits.patch "zone $(hex 32)"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the skills-lock allowance is for 64-hex hashes: a 32-hex id in skills-lock.json is still a finding" {
  put skills-lock.json "{\"skills\": {\"ui\": {\"account_id\": \"$(hex 32)\"}}}"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the skills-lock allowance is for hashes: an email in skills-lock.json is still a finding" {
  local at="@" dot="."
  put skills-lock.json "{\"skills\": {\"ui\": {\"author\": \"owner${at}mail${dot}invalid-tld-example${dot}org\", \"computedHash\": \"$(hex 64)\"}}}"
  [ "$(rules)" = "personal-email" ]
}

@test "the skills-lock allowance is for one file: a 64-hex value in another file is still a finding" {
  put skills.json "{\"computedHash\": \"$(hex 64)\"}"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the memory sync state-file allowance is one file and one length: a 64-hex value elsewhere, or a 32-hex or UUID id in the state file, is still a finding" {
  put .claude/mcp-memory/other.json "{\"hash\": \"$(hex 64)\"}"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/.claude/mcp-memory/other.json"
  put .claude/mcp-memory/context-reconcile-state.json "{\"memories\": {\"note.md\": \"$(hex 64)\"}, \"zone\": \"$(hex 32)\"}"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/.claude/mcp-memory/context-reconcile-state.json"
  put .claude/mcp-memory/context-reconcile-state.json "{\"memories\": {\"note.md\": \"$(hex 64)\"}, \"database_id\": \"$(uuid)\"}"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the memory sync state-file allowance is for hashes: an email in the state file is still a finding" {
  local at="@" dot="."
  put .claude/mcp-memory/context-reconcile-state.json "{\"hash\": \"$(hex 64)\", \"author\": \"owner${at}mail${dot}invalid-tld-example${dot}org\"}"
  [ "$(rules)" = "personal-email" ]
}

@test "a tailnet name other than the invented one is still a finding" {
  local dot="."
  put app.ts "const host = 'invented-other${dot}ts${dot}net'"
  [ "$(rules)" = "tailnet-hostname" ]
}

@test "the lock-file allowance is for ids only: an email in a .lock file is still a finding" {
  local at="@" dot="."
  put thing.lock "owner${at}mail${dot}invalid-tld-example${dot}org"
  [ "$(rules)" = "personal-email" ]
}

@test "a 32 or 64 hex id in another JSON file is still a finding" {
  put config.json "{\"account_id\": \"$(hex 32)\"}"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/config.json"
  put scripts/drift-canary/other.json "{\"aud\": \"$(hex 64)\"}"
  [ "$(rules)" = "cloudflare-id" ]
  rm -f "$PLANT/scripts/drift-canary/other.json"
  put not-stamps/registry-output.json "{\"hash\": \"$(hex 64)\"}"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the stamp and baseline JSON allowance is for ids only: an email there is still a finding" {
  local at="@" dot="."
  put stamps/registry-output.json "{\"contact\": \"owner${at}mail${dot}invalid-tld-example${dot}org\"}"
  [ "$(rules)" = "personal-email" ]
  rm -f "$PLANT/stamps/registry-output.json"
  put scripts/drift-canary/upstream-baseline.json "{\"contact\": \"owner${at}mail${dot}invalid-tld-example${dot}org\"}"
  [ "$(rules)" = "personal-email" ]
}

@test "an owner email is still a finding, beside a clone URL or in an AUTHORS-like file name" {
  local at="@" dot="."
  put README.md "git clone git@github.com:o/r.git then write to owner${at}mail${dot}invalid-tld-example${dot}org"
  [ "$(rules)" = "personal-email" ]
  rm -f "$PLANT/README.md"
  put docs/CONTRIBUTORS.md "owner${at}mail${dot}invalid-tld-example${dot}org"
  [ "$(rules)" = "personal-email" ]
}

@test "an email whose host merely contains a unit suffix is still a finding" {
  local at="@" dot="."
  put a.md "owner${at}box${dot}timer${dot}example${dot}org"
  [ "$(rules)" = "personal-email" ]
}

@test "a LAN address outside SVG path data is still a finding" {
  local dot="."
  put app.ts "const ip = '192${dot}168${dot}7${dot}9'"
  [ "$(rules)" = "lan-ip" ]
}

# ---- captured device data: fixtures from a live device -------------------------------------

@test "a Windows machine account string in a fixture is a finding" {
  local bs='\' host="DESKTOP-SYNTH42" user="example"
  put tests/fixtures/printer-jobs.json "{\"user\": \"${host}${bs}${user}\"}"
  [ "$(rules)" = "windows-account" ]
}

@test "a print job title carrying a document file name is a finding" {
  local dash="-" ext="docx"
  local title="Fake Editor ${dash} Invoice 1042 ${dash} Example Client.${ext}"
  put tests/fixtures/printer-jobs.json "{\"name\": \"${title}\"}"
  [ "$(rules)" = "print-scan-job-title" ]
}

@test "a scan job title carrying a document file name is a finding" {
  local dash="-" ext="pdf"
  local title="Fake Scanner ${dash} Example Receipt.${ext}"
  put tests/fixtures/scanner-jobs.json "{\"name\": \"${title}\"}"
  [ "$(rules)" = "print-scan-job-title" ]
}

@test "a fixture file whose name says it is real or captured is a finding" {
  put tests/fixtures/real-device-dump.json '{}'
  [ "$(rules)" = "captured-fixture-file" ]
  rm -f "$PLANT/tests/fixtures/real-device-dump.json"
  put tests/fixtures/captured-printer.json '{}'
  [ "$(rules)" = "captured-fixture-file" ]
}

@test "a synthetic fixture passes" {
  put tests/fixtures/synthetic-device.json '{"device":"synthetic","printer":{"model":"Fake 100","recentJobs":[{"name":"Synthetic test page","user":"test-user","pages":1}]},"files":["sample.pdf"]}'
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a Windows user-profile or environment-variable path is not a machine account" {
  local bs='\'
  put notes/windows.md "C:${bs}Users${bs}someone${bs}Documents${bs}notes.txt"
  put install.ps1 "\$env:TEMP${bs}setup.exe \$env:LOCALAPPDATA${bs}Programs${bs}app.exe"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "an ordinary document file name is not a print or scan job title" {
  put docs/mocks.json '{ "name": "Example rates notice.pdf" }'
  [ -z "$(rules)" ] || { rules; return 1; }
}

# ---- the one approved T3 thread id (owner decision, 15 Dec 2026) -----------------------

# approved_thread_id: the 64-hex value the shared file allowlists under mcp:launch:. It is read
# from the file, so this test holds no copy of it.
approved_thread_id() {
  grep -oE 'mcp:launch:[0-9a-f]{64}' "$REPO_ROOT/scripts/public-safe.gitleaks.toml" | head -n 1 | sed 's/^mcp:launch://'
}

@test "the one approved mcp:launch thread id is not a finding" {
  local value
  value="$(approved_thread_id)"
  [ -n "$value" ] || { echo "no approved mcp:launch value in the shared file"; return 1; }
  put ticket.md "the worker thread mcp:launch:$value is settled"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "another 64-hex id under mcp:launch: is still a finding" {
  local value other
  value="$(approved_thread_id)"
  other="$(printf '%064d' 0)"
  [ "$other" != "$value" ] || { echo "test value collides with the approved one"; return 1; }
  put ticket.md "the worker thread mcp:launch:$other is settled"
  [ "$(rules)" = "cloudflare-id" ]
}

@test "the approved value outside the mcp:launch prefix is still a finding" {
  local value
  value="$(approved_thread_id)"
  [ -n "$value" ] || { echo "no approved mcp:launch value in the shared file"; return 1; }
  put notes.md "zone $value"
  [ "$(rules)" = "cloudflare-id" ]
}

# ---- a config that extends the shared file keeps its allowlists ----------------------------------

@test "a repo config that extends the shared rules inherits every allowlist, and still hits a real value" {
  local at="@" dot="."
  mkdir -p "$PLANT/scripts"
  cp "$REPO_ROOT/scripts/public-safe.gitleaks.toml" "$PLANT/scripts/"
  printf '[extend]\npath = "scripts/public-safe.gitleaks.toml"\n' > "$PLANT/.gitleaks.toml"
  mkdir -p "$PLANT/tree"
  printf '%s\n' "loop-wake@host.timer git@github.com:o/r.git TOOL_SHA256=$(hex 64) ${at}" > "$PLANT/tree/ok.sh"
  run env -C "$PLANT" gitleaks dir tree --config .gitleaks.toml --redact=100 --no-banner --log-level error \
    --report-format json --report-path "$REPORT" --exit-code 0
  [ "$(jq length "$REPORT")" -eq 0 ] || { jq -r '.[].RuleID' "$REPORT"; return 1; }
  printf '%s\n' "owner${at}mail${dot}invalid-tld-example${dot}org" > "$PLANT/tree/bad.sh"
  run env -C "$PLANT" gitleaks dir tree --config .gitleaks.toml --redact=100 --no-banner --log-level error \
    --report-format json --report-path "$REPORT" --exit-code 0
  [ "$(jq -r '.[].RuleID' "$REPORT")" = "personal-email" ]
}

# ---- kinds a publish cut had to remove by hand ----------------------------------------------

@test "a machine name in a UNC path is a finding" {
  local bs='\'
  put notes/backup.md "copy from ${bs}${bs}EXAMPLE-PC${bs}SHARE${bs}run.txt"
  [ "$(rules)" = "machine-name" ]
}

@test "a machine name with a local mDNS suffix in text is a finding" {
  local dot="."
  put notes/ssh.md "reach example-box${dot}local over ssh"
  [ "$(rules)" = "machine-name" ]
}

@test "a household tariff value named with its supplier is a finding" {
  local key="Sup"
  key+="plier"
  put docs/billing.md "${key}: Example Energy, tariff EX-Plan 31.2c/kWh"
  [ "$(rules)" = "household-tariff" ]
}

@test "a tariff rate with no supplier named is not a finding" {
  put docs/rates.md "tariff rate 31.2c/kWh for the example plan"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a street address in a test fixture is a finding" {
  put tests/fixtures/site.json '{"address": "12 Example Street"}'
  [ "$(rules)" = "fixture-street-address" ]
}

@test "the same street address outside a fixture is not this finding" {
  put docs/site.md "12 Example Street"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a quoted owner passage in a decision record is a finding" {
  local quote='"keep the cut scanner strict for every repo"'
  put docs/decisions/0001-scanner.md "Owner said: ${quote}"
  [ "$(rules)" = "owner-quote-decision" ]
}

@test "a bare issue ref in a comment is a finding" {
  put scripts/scan.sh "# see also #35 for the scanner"
  [ "$(rules)" = "bare-issue-ref-comment" ]
}

@test "a qualified issue ref in a comment is not a finding" {
  put scripts/scan.sh "# see also agent-guardrails#35 for the scanner"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a 64-hex body hash in the memory state file is not a key when the memory name holds token or key" {
  put .claude/mcp-memory/context-reconcile-state.json "{\"memories\": {\"api-token-rotation.md\": \"$(hex 64)\", \"signing-key-policy.md\": \"$(hex 64)\"}}"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a 64-hex value under a key-like name in another file is still caught" {
  put docs/state.json "{\"memories\": {\"api-token-rotation.md\": \"$(hex 64)\"}}"
  [ -n "$(rules)" ]
}

@test "a non-hex value in the memory state file under a token-like name is still caught" {
  put .claude/mcp-memory/context-reconcile-state.json "{\"memories\": {\"api-token-rotation.md\": \"$(hex 63)g\"}}"
  [ -n "$(rules)" ]
}

# ---- home-directory paths: one rule per spelling. Each account name is built at run time
# (acct=sample is a made-up name), so this file holds no literal home path.

@test "a slash-separated home-directory path with a made-up account is a finding" {
  local acct=sample
  put docs/setup.md "config lives at /home/${acct}/repos/app/config.toml"
  put docs/mac.md "or /Users/${acct}/Library/app.plist"
  [ "$(rules)" = "home-path-slash" ] || { rules; return 1; }
}

@test "an underscore-encoded home-directory path with a made-up account is a finding" {
  local acct=sample
  put logs/trace.txt "cache key _home_${acct}_repos_app"
  [ "$(rules)" = "home-path-underscore" ] || { rules; return 1; }
}

@test "a dash-encoded home-directory path with a made-up account is a finding" {
  local acct=sample
  put .claude/projects/session.md "project dir -home-${acct}-repos-app"
  [ "$(rules)" = "home-path-dash" ] || { rules; return 1; }
}

@test "a URL-encoded home-directory path with a made-up account is a finding" {
  local acct=sample
  put docs/link.md "open file:///%2Fhome%2F${acct}%2Frepos"
  # gitleaks decodes the URL-encoded value before the slash rule runs, so the slash rule also
  # reports it. The URL rule must be among the findings.
  rules | grep -qx home-path-url || { rules; return 1; }
}

@test "home-directory paths with a placeholder account are not findings" {
  local acct=user
  put docs/setup.md "config at /home/${acct}/repos/app and /home/<user>/x"
  put docs/mac.md "or /Users/you/Library/app.plist"
  put docs/ci.md "runner work dir /home/runner/work/app"
  put logs/trace.txt "cache key _home_${acct}_repos_app"
  put .claude/projects/session.md "project dir -home-example-repos-app"
  put docs/link.md "open file:///%2Fhome%2Fexample%2Frepos"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a placeholder account followed by sentence punctuation is not a finding" {
  put docs/setup.md "files live in /home/user."
  put .claude/projects/session.md "project dir -home-your-user-repos-app"
  [ -z "$(rules)" ] || { rules; return 1; }
}

@test "a made-up account followed by sentence punctuation is a finding" {
  local acct=sample
  put docs/setup.md "files live in /home/${acct}."
  [ "$(rules)" = "home-path-slash" ] || { rules; return 1; }
}

@test "an underscore-encoded home path at the end of a line is a finding" {
  local acct=sample
  put logs/trace.txt "cache key _home_${acct}"
  [ "$(rules)" = "home-path-underscore" ] || { rules; return 1; }
}

@test "a path segment named home or Users inside a project path is not a finding" {
  put src/components/home/Header.tsx "import Header from 'src/components/home/Header'"
  put docs/site.md "see https://site.test/home/settings and site/Users/guide"
  [ -z "$(rules)" ] || { rules; return 1; }
}
