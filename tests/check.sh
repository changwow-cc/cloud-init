#!/usr/bin/env bash
# Automated verification suite: syntax check, optional shellcheck, bundle consistency,
# validator unit tests, idempotency tests, and end-to-end --dry-run tests.

set -Eeuo pipefail
export LC_ALL=C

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
    "${ROOT_DIR}/src/lib/ssh.sh"
    "${ROOT_DIR}/src/lib/ui.sh"
    "${ROOT_DIR}/src/modules/01_system.sh"
    "${ROOT_DIR}/src/modules/02_security.sh"
    "${ROOT_DIR}/src/modules/03_network.sh"
    "${ROOT_DIR}/src/modules/04_tools.sh"
    "${ROOT_DIR}/src/modules/05_docker.sh"
    "${ROOT_DIR}/scripts/build.sh"
    "${ROOT_DIR}/tests/check.sh"
    "${ROOT_DIR}/tests/fixture.sh"
    "${ROOT_DIR}/dist/init.sh"
)

for f in "${ALL_SCRIPTS[@]}"; do
    assert_ok "bash -n ${f#"${ROOT_DIR}/"}" bash -n "$f"
done

if command -v shellcheck >/dev/null 2>&1; then
    assert_ok "shellcheck bundle, build and tests" shellcheck -S warning "$ROOT_DIR/dist/init.sh" "$ROOT_DIR/scripts/build.sh" "$ROOT_DIR/tests/"*.sh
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

assert_ok "SHA-256 matches reproducible build" cmp -s "$ROOT_DIR/dist/init.sh.sha256" "$TMP_DIST/init.sh.sha256"
assert_eq "$(bash "$ROOT_DIR/dist/init.sh" --version)" "vps-init ${VPS_INIT_BUILD_VERSION:-$(cat "$ROOT_DIR/VERSION")}" "release version"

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
export VPS_INIT_TESTING=1 VPS_INIT_LOG_FILE="$TMP_DIST/test.log"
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
assert_fail "truncated OpenSSH key" validate_ssh_pubkey_line "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"
assert_fail "forced command is not a login key" validate_ssh_pubkey_line "command=\"false\" $SAMPLE_KEY"

assert_eq "$(normalize_swap_spec "auto")" "auto" "normalize_swap_spec auto"
assert_eq "$(normalize_swap_spec "off")"  "off"  "normalize_swap_spec off"
assert_eq "$(normalize_swap_spec "2G")"   "2048" "normalize_swap_spec 2G"
assert_eq "$(normalize_swap_spec "1024")" "1024" "normalize_swap_spec 1024"
assert_fail "normalize_swap_spec 10M (too small)" normalize_swap_spec "10M"

assert_ok   "validate_dns_list 1.1.1.1,8.8.8.8" validate_dns_list "1.1.1.1,8.8.8.8"
assert_fail "validate_dns_list 999.1.1.1"       validate_dns_list "999.1.1.1"
assert_ok "IPv6 full, compressed and IPv4-mapped" validate_dns_list "2001:0:0:1:2:3:4:5,::1,2001:db8::,::ffff:192.0.2.2"
for bad in ':::' '2001:db8:1' '1::2::3' '::ffff:192.0.2.300' '::12345' '1:2:3:4:5:6:7:8::' '1.1.1.1,'; do
    assert_fail "reject DNS $bad" validate_dns_list "$bad"
done

echo "=== 4. Idempotent Block & Backup Tests ==="
WORK_DIR="${TMP_DIST}/idempotent"
mkdir -p "$WORK_DIR"
export VPS_INIT_DRY_RUN=0
VPS_INIT_BACKUP_ROOT="${WORK_DIR}/backups"
export VPS_INIT_BACKUP_DIR=""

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

echo "=== 5. Bundled CLI, account consent and migration ==="
fixture() {
    local dir="$TMP_DIST/$1"
    mkdir -p "$dir"
    env -i PATH="$PATH" HOME="$dir" LC_ALL=C TEST_KEY="$SAMPLE_KEY" \
        TEST_SSHD="${TEST_SSHD:-}" TEST_HOST_KEY="${TEST_HOST_KEY:-}" \
        bash "$ROOT_DIR/tests/fixture.sh" "$dir" "$@"
}
dry() { fixture dry "$@" 2>&1; }
DRY_OUT="$(dry --ssh-port 2222 --user ops --ssh-key "$SAMPLE_KEY" --hostname vps-test-01 --dns 1.1.1.1,8.8.8.8)" \
    || { printf '%s\n' "$DRY_OUT" >&2; exit 1; }
assert_ok "UTC by default" grep -Fq "Timezone : UTC" <<< "$DRY_OUT"
assert_ok "preserve authentication with new key" grep -Fq "PasswordAuth=unchanged | PermitRootLogin=unchanged" <<< "$DRY_OUT"
assert_ok "UFW permits new and original ports" grep -Fq "2222/tcp 22/tcp 80/tcp 443/tcp" <<< "$DRY_OUT"
assert_ok "UFW allow before SSH reload" awk '/ufw allow 2222/{a=NR} /reload SSH/{b=NR} END{exit !(a && b>a)}' <<< "$DRY_OUT"
assert_ok "Fail2ban covers both ports" grep -Fq "Fail2ban : enabled (sshd port 2222,22" <<< "$DRY_OUT"
assert_ok "SSH test hint" grep -Fq "ssh -p 2222 ops@" <<< "$DRY_OUT"
assert_fail "no implicit root key" grep -Fq '/root/.ssh/authorized_keys' <<< "$DRY_OUT"
assert_ok "locked account does not change current auth" grep -Fq 'PasswordAuth=unchanged | PermitRootLogin=unchanged' <<< "$(dry --modules security --user ops)"
assert_ok "explicit hardening" grep -Fq 'PasswordAuth=no | PermitRootLogin=no' <<< "$(dry --modules security --user ops --ssh-key "$SAMPLE_KEY" --disable-password-auth --disable-root-ssh)"
assert_ok "explicit root key" grep -Fq '/root/.ssh/authorized_keys' <<< "$(dry --modules security --install-root-key --ssh-key "$SAMPLE_KEY")"
assert_fail "root key requires consent" dry --ssh-key "$SAMPLE_KEY" >/dev/null
assert_fail "existing user requires consent" dry --user existing >/dev/null
assert_fail "Docker-only also needs consent" dry --modules docker --user existing >/dev/null
assert_ok "allow existing user explicitly" dry --user existing --allow-existing-user >/dev/null
assert_fail "reject missing key for password changes" dry --user ops --disable-password-auth >/dev/null
assert_fail "reject missing key for root changes" dry --user ops --disable-root-ssh >/dev/null
assert_fail "reject malformed key before changes" dry --user ops --ssh-key 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5' >/dev/null
assert_fail "reject empty --ssh-key from a missing file" dry --user ops --ssh-key "" >/dev/null
assert_fail "cannot finalize before adding port" dry --ssh-port 2222 --finalize-ssh-port >/dev/null
assert_fail "reject invalid Docker option" dry --docker-log-files 0 >/dev/null

echo "=== RC2 session, account, wizard and firewall checks ==="
assert_ok "ordinary setup still works from a console" fixture session ""
assert_fail "no last-port removal without SSH_CONNECTION" fixture session "" --finalize-ssh-port 2>>"$TMP_DIST/expected-errors.log"
assert_fail "no password change without SSH_CONNECTION" fixture session "" --disable-password-auth 2>>"$TMP_DIST/expected-errors.log"
assert_fail "no root change without SSH_CONNECTION" fixture session "" --disable-root-ssh 2>>"$TMP_DIST/expected-errors.log"
assert_fail "old session cannot retire its own port" fixture session "192.0.2.5 12345 192.0.2.6 22" --finalize-ssh-port 2>>"$TMP_DIST/expected-errors.log"
assert_fail "reject malformed addresses" fixture session "bad 12345 192.0.2.6 2222" --disable-password-auth 2>>"$TMP_DIST/expected-errors.log"
assert_fail "reject surplus fields" fixture session "192.0.2.5 12345 192.0.2.6 2222 2222" --finalize-ssh-port 2>>"$TMP_DIST/expected-errors.log"
assert_ok "allow confirmed IPv4 session" fixture session "192.0.2.5 12345 192.0.2.6 2222" --finalize-ssh-port
assert_ok "allow confirmed IPv6 session" fixture session "2001:db8::5 12345 2001:db8::6 2222" --disable-root-ssh
assert_fail "UsePAM no blocks lockout with locked account" fixture account no L 1 2>>"$TMP_DIST/expected-errors.log"
assert_fail "UsePAM no blocks lockout with unknown status" fixture account no "" 1 2>>"$TMP_DIST/expected-errors.log"
assert_ok "UsePAM no with usable account" fixture account no P 1
assert_ok "UsePAM yes permits a locked password with key" fixture account yes L 1
assert_ok "staging without disabling access is allowed" fixture account no L 0
assert_fail "missing ssh-keygen fails explicitly" fixture missing-keygen 2>"$TMP_DIST/missing-keygen.log"
assert_ok "actionable error before confirmation" grep -Fq 'openssh-client' "$TMP_DIST/missing-keygen.log"
assert_fail "reject conflicting root settings" dry --user ops --ssh-key "$SAMPLE_KEY" --install-root-key --disable-root-ssh >/dev/null
assert_ok "wizard corrects an invalid key destination and accepts port 22" fixture wizard
assert_eq "$(cat "$TMP_DIST/wizard/default")" 2200 "socket port is the wizard default"
assert_ok "wizard flags missing key destination" grep -Fq -- '--install-root-key' "$TMP_DIST/wizard/error"
assert_ok "confirmed port matches plan" grep -Fq 'Port=22,' "$TMP_DIST/wizard/plan"
assert_eq "$(cat "$TMP_DIST/wizard/extra")" "" "no web port suggestions with active UFW"
fixture ufw active > "$TMP_DIST/ufw-active"
fixture ufw active --finalize-ssh-port > "$TMP_DIST/ufw-final"
fixture ufw inactive --finalize-ssh-port > "$TMP_DIST/ufw-final-inactive"
fixture ufw active --ufw-ports 8443 > "$TMP_DIST/ufw-explicit"
fixture ufw-env "" inactive > "$TMP_DIST/ufw-empty"
fixture ufw-env 8080 active > "$TMP_DIST/ufw-env-ports"
assert_fail "active UFW preserves source rules" grep -Fq 'ufw allow ' "$TMP_DIST/ufw-active"
assert_fail "finalizing never adds implicit web rules" grep -Eq 'ufw allow (80|443)/tcp' "$TMP_DIST/ufw-final" "$TMP_DIST/ufw-final-inactive"
assert_ok "explicit CLI ports still open" grep -Fq 'ufw allow 8443/tcp' "$TMP_DIST/ufw-explicit"
assert_fail "explicit empty environment means SSH only" grep -Eq 'ufw allow (80|443)/tcp' "$TMP_DIST/ufw-empty"
assert_ok "explicit environment ports still open" grep -Fq 'ufw allow 8080/tcp' "$TMP_DIST/ufw-env-ports"

echo "=== 6. Key installation and user configuration ==="
assert_ok "CRLF keys survive installation and recheck" fixture keys
assert_eq "$(sed -n 2p "$TMP_DIST/keys/ops/.ssh/authorized_keys")" "$SAMPLE_KEY" "separate key from unterminated comment"
assert_eq "$(grep -c '^ssh-' "$TMP_DIST/keys/ops/.ssh/authorized_keys")" 1 "ignore key comment changes"
assert_fail "does not write root file" test -e "$TMP_DIST/keys/root/.ssh/authorized_keys"
fixture vim
assert_eq "$(grep -Fc '" >>> vps-init: vim >>>' "$TMP_DIST/vim/.vimrc")" 1 "repair legacy Vim markers exactly once"
if command -v vim >/dev/null; then
    assert_ok "Vim can source generated file" vim -N -u NONE -i NONE -n -es -c "source $TMP_DIST/vim/.vimrc" -c 'qa!' </dev/null
fi
assert_ok "Btrfs native swap creation" grep -Fq 'filesystem mkswapfile --size 1024M' <<< "$(fixture btrfs)"

echo "=== 7. SSH and socket rollback ==="
assert_ok "ssh.socket detects non-default dual-stack port" fixture socket
for scenario in ssh-bad-config ssh-bad-reload ssh-no-listener ssh-ufw-open ssh-ufw-finish ssh-success ssh-final; do
    dir="$TMP_DIST/$scenario"
    mkdir -p "$dir"
    printf '# original config\n' > "$dir/sshd_config"
    printf '# original socket\n' > "$dir/socket.conf"
    printf 'initial rules\n' > "$dir/user.rules"
    if [[ "$scenario" == ssh-success || "$scenario" == ssh-final ]]; then
        assert_ok "$scenario" fixture "$scenario"
        assert_ok "new listener configured" grep -q '^ListenStream=2222$' "$dir/socket.conf"
        if [[ "$scenario" == ssh-final ]]; then
            assert_fail "old listener retired" grep -q '^ListenStream=22$' "$dir/socket.conf"
        else
            assert_ok "old listener kept" grep -q '^ListenStream=22$' "$dir/socket.conf"
        fi
    else
        assert_fail "$scenario" fixture "$scenario" 2>"$dir/stderr"
        assert_ok "failure entered rollback" grep -Fq 'Restoring files' "$dir/stderr"
        assert_fail "restored service verified" grep -Fq 'Rollback incomplete' "$dir/stderr"
        assert_eq "$(cat "$dir/sshd_config")" '# original config' "restore main config"
        assert_eq "$(cat "$dir/socket.conf")" '# original socket' "restore socket"
        assert_fail "remove new drop-in" test -e "$dir/00-vps-init.conf"
        if [[ "$scenario" == ssh-ufw-* ]]; then
            assert_eq "$(cat "$dir/user.rules")" 'initial rules' "restore firewall rules"
            assert_ok "reload restored firewall" grep -Fxq 'ufw reload' "$dir/actions"
        fi
        if [[ "$scenario" == ssh-ufw-open ]]; then
            assert_fail "SSH untouched if UFW failed to open port" grep -Fxq reload "$dir/actions"
        elif [[ "$scenario" != ssh-bad-config ]]; then
            assert_eq "$(grep -Fxc reload "$dir/actions")" 2 "reload restored configuration"
        fi
    fi
done

TEST_SSHD="$(command -v sshd || true)"
TEST_HOST_KEY="$TMP_DIST/hostkey"
if [[ -x "$TEST_SSHD" ]] && ssh-keygen -t ed25519 -q -N '' -f "$TEST_HOST_KEY" && \
    "$TEST_SSHD" -t -h "$TEST_HOST_KEY" -f /dev/null 2>/dev/null; then
    for policy in yes no; do
        dir="$TMP_DIST/ssh-real-$policy"
        mkdir -p "$dir"
        printf 'PermitRootLogin %s\nPasswordAuthentication %s\n' "$policy" "$policy" > "$dir/sshd_config"
        assert_ok "isolated real sshd -t/-T with original policy $policy" fixture "ssh-real-$policy"
        effective="$("$TEST_SSHD" -h "$TEST_HOST_KEY" -T -f "$dir/sshd_config")"
        assert_eq "$(_ssh_value "$effective" permitrootlogin)" "$policy" "keep root login policy"
        assert_eq "$(_ssh_value "$effective" passwordauthentication)" "$policy" "keep password policy"
        assert_eq "$(_ssh_ports "$effective")" "2222 22" "sshd accepts both ports"
    done
    dir="$TMP_DIST/ssh-real-harden"
    mkdir -p "$dir"
    printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' > "$dir/sshd_config"
    assert_ok "explicit disable after key install and simulated sudo check" fixture ssh-real-harden
    effective="$("$TEST_SSHD" -h "$TEST_HOST_KEY" -T -f "$dir/sshd_config")"
    assert_eq "$(_ssh_value "$effective" passwordauthentication)" no "disable password explicitly"
    assert_eq "$(_ssh_value "$effective" permitrootlogin)" no "disable root explicitly"
    cp "$dir/sshd_config" "$dir/main-first"
    cp "$dir/00-vps-init.conf" "$dir/dropin-first"
    assert_ok "repeat hardening" fixture ssh-real-harden
    assert_ok "main config unchanged on repeat" cmp -s "$dir/sshd_config" "$dir/main-first"
    assert_ok "drop-in unchanged on repeat" cmp -s "$dir/00-vps-init.conf" "$dir/dropin-first"
    printf '\nMatch Address 192.0.2.0/24\n    PubkeyAuthentication no\n' >> "$dir/sshd_config"
    assert_fail "check real remote Match Address instead of loopback" fixture ssh-real-harden 2>"$dir/match-error"
    assert_ok "remote policy prevented hardening" grep -Fq 'Public key login is disabled for ops' "$dir/match-error"
else
    echo '[SKIP] local sshd unavailable or unable to test an isolated host key'
fi

echo "=== 8. Docker logging, validation and restart recovery ==="
if command -v jq >/dev/null; then
    for scenario in docker-custom docker-invalid docker-validate-fail docker-restart-fail docker-success; do
        dir="$TMP_DIST/$scenario"
        mkdir -p "$dir"
        case "$scenario" in
            docker-custom) echo '{"log-driver":"syslog","log-opts":{"syslog-address":"udp://127.0.0.1:514"}}' ;;
            docker-invalid) echo '{' ;;
            *) echo '{"ipv6":false,"log-opts":{"labels":"test"}}' ;;
        esac > "$dir/daemon.json"
        cp "$dir/daemon.json" "$dir/original"
        case "$scenario" in
            docker-success)
                assert_ok "merge rotation" fixture "$scenario"
                assert_ok "preserve unrelated Docker config" jq -e '.ipv6==false and .["log-opts"]=={"labels":"test","max-size":"20m","max-file":"3"}' "$dir/daemon.json"
                continue ;;
            docker-custom) assert_ok "preserve alternate driver" fixture "$scenario" ;;
            *) assert_fail "$scenario" fixture "$scenario" 2>"$dir/stderr" ;;
        esac
        assert_ok "Docker config unchanged" cmp -s "$dir/daemon.json" "$dir/original"
        if [[ "$scenario" == docker-restart-fail ]]; then
            assert_eq "$(grep -c '^restart docker' "$dir/actions")" 2 "restart restored Docker config"
        else
            assert_fail "no unnecessary restart" test -e "$dir/actions"
        fi
    done
else
    echo '[SKIP] jq not installed locally'
fi

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
