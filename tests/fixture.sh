#!/usr/bin/env bash
# State below is consumed by the sourced standalone bundle.
# shellcheck disable=SC2034
# Isolated child process per case so set -e and production EXIT traps are active.
set -Eeuo pipefail
dir="$1"
scenario="$2"
shift 2
export VPS_INIT_TESTING=1 VPS_INIT_BACKUP_ROOT="$dir/backups" VPS_INIT_LOG_FILE="$dir/test.log"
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
        detect_server_ip() { echo 192.0.2.1; }
        id() { [[ "$*" == "existing" ]] && return 0; [[ "$*" == "-u existing" ]] && { echo 1001; return 0; }; return 1; }
        getent() { echo 'existing:x:1001:1001::/home/existing:/bin/bash'; }
        dpkg() { echo amd64; }
        swapon() { return 1; }
        main --yes --dry-run --swap off "$@"
        ;;
    keys)
        OPT_CREATE_USER=ops
        mkdir -p "$dir/ops/.ssh"
        printf '# cloud image' > "$dir/ops/.ssh/authorized_keys"
        _sec_configure_ssh_keys
        OPT_SSH_KEYS="$OPT_SSH_KEYS new-comment"
        _sec_configure_ssh_keys
        _sec_user_has_valid_key ops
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
    socket)
        has_systemd() { return 0; }
        systemctl() {
            if [[ "$1" == show ]]; then
                printf '[::]:2200 (Stream)\n0.0.0.0:2200 (Stream)\n'
            fi
        }
        ss() { echo 'LISTEN 0 128 *:2200 *:* users:(("systemd",pid=1,fd=24))'; }
        detect_current_ssh_port() { echo 22; }
        VPS_INIT_DRY_RUN=1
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
                OPT_CREATE_USER=ops
                OPT_DISABLE_PASSWORD_AUTH=1
                OPT_DISABLE_ROOT_SSH=1
                mkdir -p "$dir/ops"
                _sec_configure_ssh_keys
                sudo() { [[ "$*" == '-n -u ops -- /usr/bin/sudo -n /usr/bin/true' ]]; }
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
