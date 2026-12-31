#!/usr/bin/env bash
# State below is consumed by the sourced standalone bundle.
# shellcheck disable=SC2034
# Isolated child process per case so set -e and production EXIT traps are active.
set -Eeuo pipefail
dir="$1"
scenario="$2"
shift 2
export VPS_INIT_TESTING=1 VPS_INIT_BACKUP_ROOT="$dir/backups" VPS_INIT_LOG_FILE="$dir/test.log"
if [[ "$scenario" == ufw-env ]]; then export VPS_INIT_UFW_PORTS="$1"; shift; fi
source "$(dirname "$0")/../dist/init.sh"
SSH_MAIN="$dir/sshd_config"
SSH_DROPIN="$dir/00-vps-init.conf"
SSH_SOCKET_FILE="$dir/socket.conf"
DOCKER_DAEMON_FILE="$dir/daemon.json"
OPT_SSH_PORT=2222
SSH_PORT_EXPLICIT=1
OPT_SSH_KEYS="${TEST_KEY:-}"
_sec_get_home_dir() { printf '%s/%s\n' "$dir" "$1"; }
apt_install() { return 0; }
has_systemd() { return 1; }
chown() { return 0; }
case "$scenario" in
    dry)
        # Run the bundled main and all modules without consulting host accounts,
        # networking or the host distribution.
        OPT_SSH_PORT=""
        OPT_SSH_KEYS=""
        detect_os() { OS_ID=debian; OS_CODENAME=bookworm; OS_PRETTY_NAME="Test Debian"; }
        detect_current_ssh_port() { echo 22; }
        ufw() { echo 'Status: inactive'; }
        detect_server_ip() { echo 192.0.2.1; }
        id() { [[ "$*" == "existing" ]] && return 0; [[ "$*" == "-u existing" ]] && { echo 1001; return 0; }; return 1; }
        getent() { echo 'existing:x:1001:1001::/home/existing:/bin/bash'; }
        dpkg() { echo amd64; }
        swapon() { return 1; }
        main --yes --dry-run --swap off "$@"
        ;;
    keys)
        OPT_CREATE_USER=ops
        OPT_SSH_KEYS=$'# header\r\n  '"$TEST_KEY"$'\r\n\r\n'
        validate_ssh_options
        [[ "$OPT_SSH_KEYS" == "$TEST_KEY" ]]
        mkdir -p "$dir/ops/.ssh"
        printf '# cloud image' > "$dir/ops/.ssh/authorized_keys"
        _sec_configure_ssh_keys
        OPT_SSH_KEYS="$OPT_SSH_KEYS new-comment"
        _sec_configure_ssh_keys
        _sec_user_has_valid_key ops
        ;;
    session)
        SSH_CONNECTION="$1"
        shift
        parse_args "$@"
        _ssh_check_session
        ;;
    account)
        OPT_CREATE_USER=ops
        OPT_DISABLE_ROOT_SSH="$3"
        account_status="$2"
        passwd() {
            [[ "$*" == "-S ops" && -n "$account_status" ]] || return 1
            echo "ops $account_status 2026-01-01 0 99999 7 -1"
        }
        _ssh_check_account "usepam $1"
        ;;
    missing-keygen)
        OPT_CREATE_USER=ops
        PATH="$dir"
        validate_ssh_options
        ;;
    ufw|ufw-env)
        VPS_INIT_DRY_RUN=1
        state="$1"
        shift
        parse_args "$@"
        ufw() { echo "Status: $state"; }
        SSH_OLD_PORTS="2222 22"
        SSH_PORTS=2222
        _sec_begin_network_change
        _sec_open_ssh_ports
        _sec_finish_ufw
        ;;
    vim)
        printf '# >>> vps-init: vim >>>\nold\n# <<< vps-init: vim <<<\n' > "$dir/.vimrc"
        _tools_apply_configs_for_home ops "$dir"
        _tools_apply_configs_for_home ops "$dir"
        ;;
    btrfs)
        btrfs() { printf '%s\n' "$*"; }
        _system_create_swapfile btrfs 1024 "$dir/swap"
        ;;
    socket|wizard)
        has_systemd() { return 0; }
        systemctl() {
            if [[ "$1" == show ]]; then
                printf '[::]:2200 (Stream)\n0.0.0.0:2200 (Stream)\n'
            fi
        }
        ss() { echo 'LISTEN 0 128 *:2200 *:* users:(("systemd",pid=1,fd=24))'; }
        VPS_INIT_DRY_RUN=1
        [[ "$(detect_current_ssh_port)" == 2200 ]]
        if [[ "$scenario" == wizard ]]; then
            OPT_SSH_PORT=""
            OPT_SSH_KEYS=""
            detect_os() { OS_ID=debian; OS_PRETTY_NAME=Debian; }
            detect_server_ip() { echo 192.0.2.1; }
            run_interactive_ui() { run_whiptail_wizard; }
            ufw() { echo "Status: active"; }
            _whiptail() {
                case "$1 $2" in
                    '--checklist Select initialization'*) echo '"security"' ;;
                    '--inputbox SSH Port'*) echo "$5" > "$dir/default"; echo 22 ;;
                    '--inputbox Create a non-root'*) echo "" ;;
                    '--inputbox Paste a plain'*) echo "$TEST_KEY" ;;
                    '--checklist Security hardening'*)
                        if [[ -f "$dir/error" ]]; then echo '"ufw" "root_key"'; else echo '"ufw"'; fi ;;
                    '--msgbox '*)
                        [[ ! -e "$dir/error" ]] || return 1
                        echo "$2" > "$dir/error" ;;
                    '--inputbox Additional ports'*) echo "$5" > "$dir/extra" ;;
                    '--yesno '*) echo "$2" > "$dir/plan" ;;
                    *) return 1 ;;
                esac
            }
            main --dry-run
            [[ "$SSH_PORTS" == '22 2200' && "$SSH_PORT_EXPLICIT" == 1 ]]
            exit 0
        fi
        _ssh_prepare
        [[ "$SSH_PORTS" == '2222 2200' ]]
        _ssh_listening 2200
        ! _ssh_listening 80
        ;;
    ssh-*)
        SSH_OLD_PORTS=22
        OPT_ENABLE_UFW=0
        SSH_SOCKET=1
        SSH_BEFORE=$'port 22\npermitrootlogin yes\npasswordauthentication yes\nkbdinteractiveauthentication no\npubkeyauthentication yes'
        if [[ "$scenario" == ssh-final ]]; then
            SSH_OLD_PORTS="2222 22"
            OPT_FINALIZE_SSH_PORT=1
        fi
        _ssh_plan_ports
        if [[ "$scenario" == ssh-real-* ]]; then
            SSH_SOCKET=0
            test_sshd() { "$TEST_SSHD" -h "$TEST_HOST_KEY" -f "$SSH_MAIN" "$@"; }
            SSH_BEFORE="$(test_sshd -T)"
            if [[ "$scenario" == ssh-real-harden ]]; then
                SSH_CONNECTION="192.0.2.5 53455 198.51.100.4 2222"
                OPT_CREATE_USER=ops
                OPT_DISABLE_PASSWORD_AUTH=1
                OPT_DISABLE_ROOT_SSH=1
                OPT_SSH_KEYS+=$'\r'
                validate_ssh_options
                mkdir -p "$dir/ops"
                _sec_configure_ssh_keys
                passwd() { echo 'ops P 2026-01-01 0 99999 7 -1'; }
                sudo() { [[ "$*" == "-n -u ops -- /usr/bin/sudo -n $(type -P true)" ]]; }
            fi
        else
            test_sshd() {
                if [[ "$1" == -t ]]; then [[ "$scenario" != ssh-bad-config ]]; return; fi
                printf '%s\n' "$SSH_BEFORE" | grep -v '^port '
                for port in $SSH_PORTS; do printf 'port %s\n' "$port"; done
            }
        fi
        SSHD_BIN=test_sshd
        _ssh_reload() {
            echo reload >> "$dir/actions"
            [[ "$scenario" != ssh-bad-reload || ! -e "$SSH_DROPIN" ]]
        }
        _ssh_listening() {
            if [[ ! -e "$SSH_DROPIN" ]]; then
                [[ " $SSH_OLD_PORTS " == *" $1 "* ]]
            else
                [[ "$scenario" != ssh-no-listener && " $SSH_PORTS " == *" $1 "* ]]
            fi
        }
        sleep() { :; }
        if [[ "$scenario" == ssh-ufw-* ]]; then
            OPT_ENABLE_UFW=1
            if [[ "$scenario" == ssh-ufw-finish ]]; then parse_args --ufw-ports 80; fi
            UFW_FILES=("$dir/user.rules")
            ufw() {
                echo "ufw $*" >> "$dir/actions"
                case "$*" in
                    status) echo 'Status: active' ;;
                    'show added') echo 'ufw allow 22/tcp' ;;
                    'allow 2222/tcp'*) echo 'candidate' > "$dir/user.rules"; [[ "$scenario" != ssh-ufw-open ]] ;;
                    'allow 80/tcp'*) return 1 ;;
                esac
            }
        fi
        _sec_begin_network_change
        _sec_open_ssh_ports
        _ssh_apply
        _sec_finish_ufw
        commit_config_change
        ;;
    docker-*)
        has_systemd() { return 0; }
        systemctl() {
            echo "$*" >> "$dir/actions"
            if [[ "$1" == restart && "$scenario" == docker-restart-fail ]]; then
                cmp -s "$dir/original" "$DOCKER_DAEMON_FILE"
            fi
        }
        dockerd() {
            if [[ "$1" == --help ]]; then echo --validate; return 0; fi
            [[ "$scenario" != docker-validate-fail ]]
        }
        _docker_configure_daemon
        ;;
    *) exit 2 ;;
esac
