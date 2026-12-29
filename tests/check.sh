#!/usr/bin/env bash
# Automated verification suite: syntax check, optional shellcheck, bundle consistency,
# validator unit tests, idempotency tests, and end-to-end --dry-run tests.

set -Eeuo pipefail

ROOT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

ok() {
    PASS=$(( PASS + 1 ))
    printf '[PASS] %s\n' "$1"
}

fail() {
    FAIL=$(( FAIL + 1 ))
    printf '[FAIL] %s\n' "$1" >&2
}

assert_eq() {
    local actual="$1" expected="$2" label="$3"
    if [[ "$actual" == "$expected" ]]; then
        ok "$label"
    else
        fail "${label} (expected='${expected}', actual='${actual}')"
    fi
}

assert_ok() {
    local label="$1"
    shift
    if "$@"; then
        ok "$label"
    else
        fail "$label"
    fi
}

assert_fail() {
    local label="$1"
    shift
    if "$@"; then
        fail "$label"
    else
        ok "$label"
    fi
}

echo "=== 1. Bash Syntax & Optional ShellCheck ==="
ALL_SCRIPTS=(
    "${ROOT_DIR}/src/main.sh"
    "${ROOT_DIR}/src/lib/core.sh"
    "${ROOT_DIR}/src/lib/validate.sh"
    "${ROOT_DIR}/src/lib/ui.sh"
    "${ROOT_DIR}/src/modules/01_system.sh"
    "${ROOT_DIR}/src/modules/02_security.sh"
    "${ROOT_DIR}/src/modules/03_network.sh"
    "${ROOT_DIR}/src/modules/04_tools.sh"
    "${ROOT_DIR}/src/modules/05_docker.sh"
    "${ROOT_DIR}/scripts/build.sh"
    "${ROOT_DIR}/dist/init.sh"
)

for f in "${ALL_SCRIPTS[@]}"; do
    assert_ok "bash -n ${f#"${ROOT_DIR}/"}" bash -n "$f"
done

if command -v shellcheck >/dev/null 2>&1; then
    assert_ok "shellcheck dist/init.sh" shellcheck -S warning "${ROOT_DIR}/dist/init.sh"
else
    printf '[SKIP] shellcheck not installed locally\n'
fi

echo "=== 2. Bundle Consistency & Policy Checks ==="
TMP_DIST="$(mktemp -d)"
trap 'rm -rf "$TMP_DIST"' EXIT

bash "${ROOT_DIR}/scripts/build.sh" "$TMP_DIST" >/dev/null
if cmp -s "${ROOT_DIR}/dist/init.sh" "${TMP_DIST}/init.sh"; then
    ok "dist/init.sh matches fresh build"
else
    fail "dist/init.sh is out of date (run 'make build')"
fi

if [[ -f "${ROOT_DIR}/dist/init.sh.sha256" ]]; then
    assert_ok "sha256sum verifies dist/init.sh" bash -c "cd '${ROOT_DIR}/dist' && sha256sum -c init.sh.sha256 >/dev/null"
else
    fail "dist/init.sh.sha256 missing"
fi

# Verify Shanghai is never referenced anywhere in src/ or dist/
if grep -rni "shanghai" "${ROOT_DIR}/src" "${ROOT_DIR}/dist" >/dev/null 2>&1; then
    fail "Found unexpected 'Shanghai' reference in src/ or dist/"
else
    ok "No 'Shanghai' timezone references in src/ or dist/"
fi

# Verify no hardcoded GitHub URLs in runtime scripts
if grep -rni "github\.com" "${ROOT_DIR}/src" "${ROOT_DIR}/dist" "${ROOT_DIR}/scripts" >/dev/null 2>&1; then
    fail "Found hardcoded github.com dependency in scripts"
else
    ok "Zero GitHub platform dependency in src/, scripts/, and dist/"
fi

echo "=== 3. Validator Unit Tests ==="
VPS_INIT_TESTING=1
# shellcheck source=src/main.sh
source "${ROOT_DIR}/src/main.sh"

assert_ok   "validate_port 22"           validate_port 22
assert_ok   "validate_port 2222"         validate_port 2222
assert_ok   "validate_port 65535"        validate_port 65535
assert_fail "validate_port 0"            validate_port 0
assert_fail "validate_port 65536"        validate_port 65536
assert_fail "validate_port abc"          validate_port abc

assert_ok   "validate_ufw_ports_list 80,443"              validate_ufw_ports_list "80,443"
assert_ok   "validate_ufw_ports_list 80,443/tcp,51820/udp" validate_ufw_ports_list "80,443/tcp,51820/udp"
assert_ok   "validate_ufw_ports_list 8000:8100/tcp"       validate_ufw_ports_list "8000:8100/tcp"
assert_fail "validate_ufw_ports_list bad"                 validate_ufw_ports_list "80,abc"

assert_ok   "validate_username ops"      validate_username "ops"
assert_fail "validate_username root"     validate_username "root"
assert_fail "validate_username BadUser"  validate_username "BadUser"

assert_ok   "validate_hostname vps-01"   validate_hostname "vps-01"
assert_fail "validate_hostname -bad"     validate_hostname "-bad"

assert_ok   "validate_timezone UTC"      validate_timezone "UTC"
assert_fail "validate_timezone Bad/Zone" validate_timezone "Bad/Zone"

SAMPLE_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@vps"
assert_ok   "validate_ssh_pubkey_line ed25519" validate_ssh_pubkey_line "$SAMPLE_KEY"
assert_fail "validate_ssh_pubkey_line garbage" validate_ssh_pubkey_line "not-a-valid-key"

assert_eq "$(normalize_swap_spec "auto")" "auto" "normalize_swap_spec auto"
assert_eq "$(normalize_swap_spec "off")"  "off"  "normalize_swap_spec off"
assert_eq "$(normalize_swap_spec "2G")"   "2048" "normalize_swap_spec 2G"
assert_eq "$(normalize_swap_spec "1024")" "1024" "normalize_swap_spec 1024"
assert_fail "normalize_swap_spec 10M (too small)" normalize_swap_spec "10M"

assert_ok   "validate_dns_list 1.1.1.1,8.8.8.8" validate_dns_list "1.1.1.1,8.8.8.8"
assert_fail "validate_dns_list 999.1.1.1"       validate_dns_list "999.1.1.1"

echo "=== 4. Idempotent Block & Backup Tests ==="
WORK_DIR="${TMP_DIST}/idempotent"
mkdir -p "$WORK_DIR"
VPS_INIT_DRY_RUN=0
VPS_INIT_BACKUP_ROOT="${WORK_DIR}/backups"
VPS_INIT_BACKUP_DIR=""

TARGET_RC="${WORK_DIR}/bashrc"
printf '# original user content\nexport FOO=1\n' > "$TARGET_RC"

ensure_managed_block "$TARGET_RC" "bash" 'alias ll="ls -alFh"' ""
ensure_managed_block "$TARGET_RC" "bash" 'alias ll="ls -alFh"' ""
COUNT_START="$(grep -Fc '# >>> vps-init: bash >>>' "$TARGET_RC")"
assert_eq "$COUNT_START" "1" "ensure_managed_block is idempotent (exactly 1 block after 2 runs)"

ensure_managed_block "$TARGET_RC" "bash" 'alias ll="ls -la"' ""
assert_ok "ensure_managed_block updates existing block in-place" grep -Fq 'alias ll="ls -la"' "$TARGET_RC"
assert_ok "ensure_managed_block preserves original user content" grep -Fq 'export FOO=1' "$TARGET_RC"

BACKUP_MATCH="$(find "$VPS_INIT_BACKUP_ROOT" -type f -name bashrc | wc -l | xargs)"
assert_eq "$BACKUP_MATCH" "1" "backup_file creates original backup once without overwriting"

echo "=== 5. End-to-End Dry-Run Tests on dist/init.sh ==="
DRY_OUT="$(bash "${ROOT_DIR}/dist/init.sh" --dry-run --yes \
    --ssh-port 2222 \
    --user ops \
    --ssh-key "$SAMPLE_KEY" \
    --hostname vps-test-01 \
    --dns 1.1.1.1,8.8.8.8 2>&1)"

assert_ok "dry-run runs with UTC default"          grep -Fq "Timezone : UTC" <<< "$DRY_OUT"
assert_ok "dry-run configures custom SSH port 2222" grep -Fq "Port 2222" <<< "$DRY_OUT"
assert_ok "dry-run disables password auth with key" grep -Fq "PasswordAuth=no" <<< "$DRY_OUT"
assert_ok "dry-run allows SSH 2222 + 80 + 443 UFW"  grep -Fq "2222/tcp 80/tcp 443/tcp" <<< "$DRY_OUT"
assert_ok "dry-run enables Fail2ban on port 2222"   grep -Fq "Fail2ban : enabled (sshd port 2222" <<< "$DRY_OUT"
assert_ok "dry-run outputs SSH test hint"           grep -Fq "ssh -p 2222 ops@" <<< "$DRY_OUT"

# Anti-lockout test: running WITHOUT any SSH key must keep PasswordAuthentication=yes
DRY_NOKEY="$(bash "${ROOT_DIR}/dist/init.sh" --dry-run --yes --modules security --ssh-port 2200 --user testnewuser 2>&1)"
assert_ok "anti-lockout warns when no SSH key exists" grep -Fq "Anti-lockout" <<< "$DRY_NOKEY"
assert_ok "anti-lockout keeps PasswordAuth=yes"       grep -Fq "PasswordAuth=yes" <<< "$DRY_NOKEY"

echo ""
printf 'Summary: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
