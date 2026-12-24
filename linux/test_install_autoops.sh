#!/usr/bin/env bash
#
# Copyright Elasticsearch B.V. and/or licensed to Elasticsearch B.V. under one
# or more contributor license agreements. Licensed under the Elastic License
# 2.0; you may not use this file except in compliance with the Elastic License
# 2.0.
#
# Tests for install_autoops.sh.
#
# Runs the script against a made-up agent package and mock sudo, systemctl and
# curl commands, so it needs no root, no systemd and no network.
#
# Usage: bash linux/test_install_autoops.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_SCRIPT="${SCRIPT_DIR}/install_autoops.sh"

PASSED=0
FAILED=0

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

MOCK_BIN="${WORK}/bin"
MOCK_ROOT="${WORK}/root"   # stands in for / when the script writes under /etc
MOCK_LOG="${WORK}/calls.log"
CACHE="${WORK}/cache"
VERSION="9.9.9"
mkdir -p "$MOCK_BIN" "$CACHE"

case "$(uname -m)" in
  x86_64|amd64) ARCH="x86_64" ;;
  *) ARCH="arm64" ;;
esac

# A made-up package: the sample configuration and an "elastic-agent" that only records its call.
PKG="elastic-agent-${VERSION}-linux-${ARCH}"
mkdir -p "${WORK}/pkg/${PKG}/otel_samples"
echo "new-configuration" >"${WORK}/pkg/${PKG}/otel_samples/autoops_es.yml"
cat >"${WORK}/pkg/${PKG}/elastic-agent" <<'EOF'
#!/usr/bin/env bash
echo "elastic-agent $*" >>"$MOCK_LOG"
echo "config=$(cat "$(dirname "$0")/elastic-agent.yml" 2>/dev/null)" >>"$MOCK_LOG"
exit "${MOCK_INSTALL_RC:-0}"
EOF
chmod +x "${WORK}/pkg/${PKG}/elastic-agent"
tar -czf "${CACHE}/${PKG}.tar.gz" -C "${WORK}/pkg" "$PKG"

# sudo: runs the command as the current user, with /etc redirected into MOCK_ROOT.
cat >"${MOCK_BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
args=()
for a in "$@"; do
  [[ "$a" == /etc/* ]] && a="${MOCK_ROOT}${a}"
  args+=("$a")
done
exec "${args[@]}"
EOF
cat >"${MOCK_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$MOCK_LOG"
EOF
cat >"${MOCK_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$MOCK_LOG"
exit 1
EOF
chmod +x "${MOCK_BIN}/sudo" "${MOCK_BIN}/systemctl" "${MOCK_BIN}/curl"

ENV_FILE="${MOCK_ROOT}/etc/systemd/system/elastic-agent.service.d/autoops-env.conf"
MEMORY_FILE="${MOCK_ROOT}/etc/systemd/system/elastic-agent.service.d/autoops-memory.conf"
INSTALL_DIR="${WORK}/opt/Elastic/Agent"
TEST_GOMEMLIMIT=""      # GOMEMLIMIT in the environment of the script
TEST_MEMORY_LIMIT=""    # AUTOOPS_MEMORY_LIMIT in the environment of the script
OUTPUT=""
RC=0

# run_install [args...]: runs the script with the required flags plus the given ones.
run_install() {
  : >"$MOCK_LOG"
  OUTPUT="$(GOMEMLIMIT="$TEST_GOMEMLIMIT" AUTOOPS_MEMORY_LIMIT="$TEST_MEMORY_LIMIT" \
    PATH="${MOCK_BIN}:${PATH}" MOCK_LOG="$MOCK_LOG" MOCK_ROOT="$MOCK_ROOT" \
    MOCK_INSTALL_RC="${MOCK_INSTALL_RC:-0}" AUTOOPS_INSTALL_DIR="$INSTALL_DIR" \
    bash "$INSTALL_SCRIPT" --version "$VERSION" --cache-dir "$CACHE" \
    --es-endpoint http://es.test:9200 --otel-endpoint http://otel.test:4318 \
    --ccm-api-key TEST-KEY "$@" 2>&1)"
  RC=$?
}

reset_state() {
  rm -rf "$MOCK_ROOT" "${WORK}/opt"
  MOCK_INSTALL_RC=0
  TEST_GOMEMLIMIT=""
  TEST_MEMORY_LIMIT=""
}

log_test() { echo; echo "TEST: $1"; }
pass() { PASSED=$((PASSED + 1)); echo "  ok: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAILED: $1"; }
assert_rc() { if [[ "$RC" == "$1" ]]; then pass "exit code $1"; else fail "exit code is $RC, expected $1"; echo "$OUTPUT" | sed 's/^/    /'; fi; }
assert_output() { if [[ "$OUTPUT" == *"$1"* ]]; then pass "output has: $1"; else fail "output lacks: $1"; fi; }
assert_no_output() { if [[ "$OUTPUT" != *"$1"* ]]; then pass "output does not have: $1"; else fail "output has: $1"; fi; }
assert_called() { if grep -qF -- "$1" "$MOCK_LOG"; then pass "called: $1"; else fail "not called: $1"; fi; }
assert_not_called() { if ! grep -qF -- "$1" "$MOCK_LOG"; then pass "not called: $1"; else fail "called: $1"; fi; }
assert_file_has() { if grep -qxF -- "$2" "$1" 2>/dev/null; then pass "$(basename "$1") has: $2"; else fail "$(basename "$1") lacks: $2"; fi; }
assert_file_lacks() { if ! grep -qF -- "$2" "$1" 2>/dev/null; then pass "$(basename "$1") does not have: $2"; else fail "$(basename "$1") has: $2"; fi; }
assert_no_file() { if [[ ! -e "$1" ]]; then pass "no $(basename "$1")"; else fail "$(basename "$1") exists"; fi; }
assert_nothing_called() { if [[ ! -s "$MOCK_LOG" ]]; then pass "no command was run"; else fail "commands were run: $(tr '\n' ';' <"$MOCK_LOG")"; fi; }

if command -v elastic-agent >/dev/null 2>&1; then
  echo "A real elastic-agent is installed on this machine; these tests cannot run here."
  exit 1
fi

log_test "fresh machine: installs without --force and writes the environment file"
reset_state
run_install
assert_rc 0
assert_called "elastic-agent install --non-interactive"
assert_not_called "--force"
assert_called "config=new-configuration"
assert_called "systemctl restart elastic-agent"
assert_output "Done."
if grep -q 'ELASTIC_CLOUD_CONNECTED_MODE_API_KEY=TEST-KEY' "$ENV_FILE" 2>/dev/null; then pass "environment file written"; else fail "environment file not written"; fi
if ! grep -q 'AUTOOPS_TOKEN' "$ENV_FILE" 2>/dev/null; then pass "environment file has no token"; else fail "environment file has a token"; fi

log_test "existing install: stops before changing anything"
reset_state
mkdir -p "$INSTALL_DIR" "$(dirname "$ENV_FILE")"
echo 'Environment="AUTOOPS_TOKEN=OLD"' >"$ENV_FILE"
run_install
assert_rc 1
assert_output "already installed"
assert_output "--reinstall"
assert_output "Nothing was changed."
assert_no_output "Done."
assert_nothing_called
if grep -q 'AUTOOPS_TOKEN=OLD' "$ENV_FILE"; then pass "environment file untouched"; else fail "environment file was changed"; fi

log_test "existing install: the secret is not printed"
assert_no_output "TEST-KEY"

log_test "existing install with --reinstall: replaces it with --force and the new configuration"
reset_state
mkdir -p "$INSTALL_DIR" "$(dirname "$ENV_FILE")"
echo 'Environment="AUTOOPS_TOKEN=OLD"' >"$ENV_FILE"
run_install --reinstall
assert_rc 0
assert_called "elastic-agent install --non-interactive --force"
assert_called "config=new-configuration"
assert_called "systemctl restart elastic-agent"
assert_output "Replacing the installed Elastic Agent"
if ! grep -q 'AUTOOPS_TOKEN' "$ENV_FILE"; then pass "token removed from the environment file"; else fail "token still in the environment file"; fi
if grep -q 'ELASTIC_CLOUD_CONNECTED_MODE_API_KEY=TEST-KEY' "$ENV_FILE"; then pass "API key written"; else fail "API key not written"; fi

log_test "--reinstall on a fresh machine: a normal install"
reset_state
run_install --reinstall
assert_rc 0
assert_called "elastic-agent install --non-interactive"
assert_not_called "--force"

log_test "install fails: stops, keeps the environment file, does not restart"
reset_state
mkdir -p "$(dirname "$ENV_FILE")"
echo 'Environment="KEEP=1"' >"$ENV_FILE"
MOCK_INSTALL_RC=1
run_install
assert_rc 1
assert_output "installation failed"
assert_no_output "Done."
assert_not_called "systemctl"
if grep -q 'KEEP=1' "$ENV_FILE"; then pass "environment file untouched"; else fail "environment file was changed"; fi

log_test "reinstall fails: says the previous agent may be gone"
reset_state
mkdir -p "$INSTALL_DIR"
MOCK_INSTALL_RC=1
run_install --reinstall
assert_rc 1
assert_output "previous agent may already have been removed"
assert_not_called "systemctl"

log_test "no memory limit: no GOMEMLIMIT and no MemoryMax"
reset_state
run_install
assert_rc 0
assert_file_lacks "$ENV_FILE" "GOMEMLIMIT"
assert_file_lacks "$MEMORY_FILE" "MemoryMax"
assert_output "Memory limit: not set, so GOMEMLIMIT is not set either."

log_test "--memory-limit 512Mi: MemoryMax and GOMEMLIMIT at 80%"
reset_state
run_install --memory-limit 512Mi
assert_rc 0
assert_file_has "$MEMORY_FILE" "[Service]"
assert_file_has "$MEMORY_FILE" "MemoryMax=536870912"
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=409MiB"'
assert_output "GOMEMLIMIT: 409MiB (80% of the memory limit)"

log_test "--memory-limit 2Gi: GOMEMLIMIT follows the limit"
reset_state
run_install --memory-limit 2Gi
assert_rc 0
assert_file_has "$MEMORY_FILE" "MemoryMax=2147483648"
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=1638MiB"'

log_test "AUTOOPS_MEMORY_LIMIT: the same as --memory-limit"
reset_state
TEST_MEMORY_LIMIT=1Gi
run_install
assert_rc 0
assert_file_has "$MEMORY_FILE" "MemoryMax=1073741824"
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=819MiB"'

log_test "--gomemlimit with --memory-limit: the given value wins"
reset_state
run_install --memory-limit 1Gi --gomemlimit 700MiB
assert_rc 0
assert_file_has "$MEMORY_FILE" "MemoryMax=1073741824"
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=700MiB"'
assert_file_lacks "$ENV_FILE" "819MiB"
assert_output "GOMEMLIMIT: 700MiB (as you set it)"

log_test "GOMEMLIMIT in the environment: wins over the derived value"
reset_state
TEST_GOMEMLIMIT=600MiB
run_install --memory-limit 1Gi
assert_rc 0
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=600MiB"'
assert_file_lacks "$ENV_FILE" "819MiB"

log_test "--gomemlimit without a memory limit: set as given, no MemoryMax"
reset_state
run_install --gomemlimit 400MiB
assert_rc 0
assert_file_has "$ENV_FILE" 'Environment="GOMEMLIMIT=400MiB"'
assert_file_lacks "$MEMORY_FILE" "MemoryMax"

log_test "--reinstall without --memory-limit: the old limit does not stay behind"
reset_state
run_install --memory-limit 512Mi
mkdir -p "$INSTALL_DIR"
run_install --reinstall
assert_rc 0
assert_file_lacks "$MEMORY_FILE" "MemoryMax"
assert_file_lacks "$ENV_FILE" "GOMEMLIMIT"

log_test "bad --memory-limit: stops before changing anything"
for bad in 512 512MB 1.5Gi 0Mi 1Mi "512Mi extra"; do
  reset_state
  run_install --memory-limit "$bad"
  assert_rc 1
  assert_nothing_called
  assert_no_file "$ENV_FILE"
done

log_test "bad --gomemlimit: stops before changing anything"
for bad in 400Mi abc 0 '400MiB"'; do
  reset_state
  run_install --gomemlimit "$bad"
  assert_rc 1
  assert_nothing_called
  assert_no_file "$ENV_FILE"
done

echo
echo "=============================="
echo "Tests passed: ${PASSED}"
echo "Tests failed: ${FAILED}"
echo "=============================="
[[ "$FAILED" -eq 0 ]]
