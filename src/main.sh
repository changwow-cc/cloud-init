#!/usr/bin/env bash
# VPS Initialization Script (Debian / Ubuntu)
# Modular source entrypoint; bundled into dist/init.sh by scripts/build.sh

set -Eeuo pipefail

# Injected by scripts/build.sh when bundled
VPS_INIT_VERSION="${VPS_INIT_VERSION:-dev}"

# Resolve directory when running directly from src/main.sh (not used in bundled dist/init.sh)
_resolve_script_dir() {
    local src="${BASH_SOURCE[0]:-}"
    if [[ -n "$src" && -e "$src" ]]; then
        cd -P -- "$(dirname -- "$src")" && pwd
    else
        pwd
    fi
}

# @@VPS_INIT_BUNDLE_START@@
SCRIPT_DIR="$(_resolve_script_dir)"
if [[ "$VPS_INIT_VERSION" == dev && -f "$SCRIPT_DIR/../VERSION" ]]; then
    VPS_INIT_VERSION="$(cat "$SCRIPT_DIR/../VERSION")"
fi
# shellcheck source=src/lib/core.sh
source "${SCRIPT_DIR}/lib/core.sh"
# shellcheck source=src/lib/validate.sh
source "${SCRIPT_DIR}/lib/validate.sh"
# shellcheck source=src/lib/ssh.sh
source "${SCRIPT_DIR}/lib/ssh.sh"
# shellcheck source=src/lib/ui.sh
source "${SCRIPT_DIR}/lib/ui.sh"
# shellcheck source=src/modules/01_system.sh
source "${SCRIPT_DIR}/modules/01_system.sh"
# shellcheck source=src/modules/02_security.sh
source "${SCRIPT_DIR}/modules/02_security.sh"
# shellcheck source=src/modules/03_network.sh
source "${SCRIPT_DIR}/modules/03_network.sh"
# shellcheck source=src/modules/04_tools.sh
source "${SCRIPT_DIR}/modules/04_tools.sh"
# shellcheck source=src/modules/05_docker.sh
source "${SCRIPT_DIR}/modules/05_docker.sh"
# @@VPS_INIT_BUNDLE_END@@

# --- Default configuration (all overridable via VPS_INIT_* env vars or CLI flags) ---
VPS_INIT_YES="${VPS_INIT_YES:-0}"
VPS_INIT_DRY_RUN="${VPS_INIT_DRY_RUN:-0}"
VPS_INIT_LOG_FILE="${VPS_INIT_LOG_FILE:-/var/log/vps-init.log}"
VPS_INIT_BACKUP_ROOT="${VPS_INIT_BACKUP_ROOT:-/var/backups/vps-init}"

MOD_SYSTEM="${VPS_INIT_MOD_SYSTEM:-1}"
MOD_SECURITY="${VPS_INIT_MOD_SECURITY:-1}"
MOD_NETWORK="${VPS_INIT_MOD_NETWORK:-1}"
MOD_TOOLS="${VPS_INIT_MOD_TOOLS:-1}"
MOD_DOCKER="${VPS_INIT_MOD_DOCKER:-1}"

OPT_APT_UPGRADE="${VPS_INIT_APT_UPGRADE:-1}"
OPT_TIMEZONE="${VPS_INIT_TIMEZONE:-UTC}"
OPT_HOSTNAME="${VPS_INIT_HOSTNAME:-}"
OPT_SWAP_MODE="${VPS_INIT_SWAP:-auto}"

OPT_CREATE_USER="${VPS_INIT_USER:-}"
OPT_ALLOW_EXISTING_USER="${VPS_INIT_ALLOW_EXISTING_USER:-0}"
OPT_SSH_PORT="${VPS_INIT_SSH_PORT:-}"
OPT_SSH_KEYS="${VPS_INIT_SSH_KEY:-}"
OPT_INSTALL_ROOT_KEY="${VPS_INIT_INSTALL_ROOT_KEY:-0}"
OPT_DISABLE_PASSWORD_AUTH="${VPS_INIT_DISABLE_PASSWORD_AUTH:-0}"
OPT_DISABLE_ROOT_SSH="${VPS_INIT_DISABLE_ROOT_SSH:-0}"
OPT_FINALIZE_SSH_PORT="${VPS_INIT_FINALIZE_SSH_PORT:-0}"
OPT_ENABLE_UFW="${VPS_INIT_ENABLE_UFW:-1}"
OPT_UFW_PORTS="${VPS_INIT_UFW_PORTS:-80,443}"
OPT_ENABLE_FAIL2BAN="${VPS_INIT_ENABLE_FAIL2BAN:-1}"

OPT_ENABLE_BBR="${VPS_INIT_ENABLE_BBR:-1}"
OPT_DNS_SERVERS="${VPS_INIT_DNS:-}"

OPT_INSTALL_TOOLS="${VPS_INIT_INSTALL_TOOLS:-1}"
OPT_CONFIGURE_SHELL="${VPS_INIT_CONFIGURE_SHELL:-1}"

OPT_DOCKER_LOG_MAX_SIZE="${VPS_INIT_DOCKER_LOG_MAX_SIZE:-20m}"
OPT_DOCKER_LOG_MAX_FILE="${VPS_INIT_DOCKER_LOG_MAX_FILE:-3}"

print_usage() {
    cat <<'EOF'
VPS Init - Modular Debian/Ubuntu VPS Initialization Script

Usage:
  Interactive (whiptail TUI):
    curl -fsSL https://<your-site>/init.sh | sudo bash

  Unattended (CLI flags / env vars):
    curl -fsSL https://<your-site>/init.sh | sudo bash -s -- [OPTIONS]

General Options:
  -y, --yes                  Non-interactive mode (use defaults/flags/env vars)
      --dry-run              Simulate all steps without modifying the system
      --log-file PATH        Log file path (default: /var/log/vps-init.log)
      --modules LIST         Run only listed modules: system,security,network,tools,docker
      --skip-system          Skip Module 1 (system base)
      --skip-security        Skip Module 2 (security hardening)
      --skip-network         Skip Module 3 (network tuning)
      --skip-tools           Skip Module 4 (CLI tools & shell config)
      --skip-docker          Skip Module 5 (Docker & Compose)
  -v, --version              Show version
  -h, --help                 Show this help message

Module 1 - System Base:
      --timezone TZ          System timezone (default: UTC)
      --hostname NAME        Set system hostname (default: keep current)
      --swap SPEC            Swap strategy: auto | off | 1G | 2G | <MB> (default: auto)
      --no-apt-upgrade       Skip apt-get upgrade

Module 2 - Security Hardening:
      --ssh-port PORT        Add SSH port and keep current ports during migration
      --finalize-ssh-port    Retire old managed listeners after testing --ssh-port
      --user NAME            Create non-root user with passwordless sudo
      --allow-existing-user  Permit changes to an existing user, including NOPASSWD sudo
      --ssh-key KEY          Plain OpenSSH public key (repeatable, targets --user)
      --install-root-key     Explicitly install --ssh-key for root too
      --keep-password-auth   Preserve current authentication settings (default)
      --disable-password-auth  Disable password and keyboard-interactive with --ssh-key
      --disable-root-ssh     Set PermitRootLogin no (requires --user and --ssh-key)
      --ufw-ports LIST       Extra UFW ports besides SSH (default: 80,443; empty for SSH only)
      --no-ufw               Disable UFW firewall setup
      --no-fail2ban          Disable Fail2ban installation & setup

Module 3 - Network Tuning:
      --no-bbr               Skip BBR & sysctl TCP tuning
      --dns LIST             Custom DNS IPs, comma-separated (e.g. 1.1.1.1,8.8.8.8)

Module 4 - Tools & Shell:
      --no-shell-config      Install tools without modifying .bashrc / .vimrc / .tmux.conf

Module 5 - Docker:
      --docker-log-size SZ   Docker json-file max-size (default: 20m)
      --docker-log-files N   Docker json-file max-file (default: 3)

Environment Variables:
  VPS_INIT_YES, VPS_INIT_DRY_RUN, VPS_INIT_TIMEZONE, VPS_INIT_HOSTNAME,
  VPS_INIT_SWAP, VPS_INIT_SSH_PORT, VPS_INIT_USER, VPS_INIT_SSH_KEY,
  VPS_INIT_UFW_PORTS, VPS_INIT_DNS, etc.
EOF
}

_apply_modules_csv() {
    local csv="$1"
    MOD_SYSTEM=0; MOD_SECURITY=0; MOD_NETWORK=0; MOD_TOOLS=0; MOD_DOCKER=0
    local items=()
    IFS=',' read -r -a items <<< "$csv"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]' | xargs)"
        case "$item" in
            system)   MOD_SYSTEM=1 ;;
            security) MOD_SECURITY=1 ;;
            network)  MOD_NETWORK=1 ;;
            tools)    MOD_TOOLS=1 ;;
            docker)   MOD_DOCKER=1 ;;
            "")       ;;
            *)        die "Unknown module in --modules: '${item}'. Valid: system,security,network,tools,docker" ;;
        esac
    done
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes)
                VPS_INIT_YES=1
                shift
                ;;
            --dry-run)
                VPS_INIT_DRY_RUN=1
                shift
                ;;
            --log-file)
                [[ $# -ge 2 ]] || die "--log-file requires a value"
                VPS_INIT_LOG_FILE="$2"
                shift 2
                ;;
            --modules)
                [[ $# -ge 2 ]] || die "--modules requires a comma-separated list"
                _apply_modules_csv "$2"
                shift 2
                ;;
            --skip-system)   MOD_SYSTEM=0; shift ;;
            --skip-security) MOD_SECURITY=0; shift ;;
            --skip-network)  MOD_NETWORK=0; shift ;;
            --skip-tools)    MOD_TOOLS=0; shift ;;
            --skip-docker)   MOD_DOCKER=0; shift ;;

            --timezone)
                [[ $# -ge 2 ]] || die "--timezone requires a value"
                OPT_TIMEZONE="$2"
                shift 2
                ;;
            --hostname)
                [[ $# -ge 2 ]] || die "--hostname requires a value"
                OPT_HOSTNAME="$2"
                shift 2
                ;;
            --swap)
                [[ $# -ge 2 ]] || die "--swap requires a value"
                OPT_SWAP_MODE="$2"
                shift 2
                ;;
            --no-apt-upgrade)
                OPT_APT_UPGRADE=0
                shift
                ;;

            --ssh-port)
                [[ $# -ge 2 ]] || die "--ssh-port requires a value"
                OPT_SSH_PORT="$2"
                shift 2
                ;;
            --finalize-ssh-port) OPT_FINALIZE_SSH_PORT=1; shift ;;
            --allow-existing-user) OPT_ALLOW_EXISTING_USER=1; shift ;;
            --install-root-key) OPT_INSTALL_ROOT_KEY=1; shift ;;
            --disable-password-auth) OPT_DISABLE_PASSWORD_AUTH=1; shift ;;
            --user)
                [[ $# -ge 2 ]] || die "--user requires a value"
                OPT_CREATE_USER="$2"
                shift 2
                ;;
            --ssh-key)
                [[ $# -ge 2 ]] || die "--ssh-key requires a value"
                [[ -n "$2" ]] || die "--ssh-key is empty. Check the public key file."
                if [[ -n "$OPT_SSH_KEYS" ]]; then
                    OPT_SSH_KEYS+=$'\n'"$2"
                else
                    OPT_SSH_KEYS="$2"
                fi
                shift 2
                ;;
            --keep-password-auth)
                OPT_DISABLE_PASSWORD_AUTH=0
                shift
                ;;
            --disable-root-ssh)
                OPT_DISABLE_ROOT_SSH=1
                shift
                ;;
            --ufw-ports)
                [[ $# -ge 2 ]] || die "--ufw-ports requires a value"
                OPT_UFW_PORTS="$2"
                shift 2
                ;;
            --no-ufw)
                OPT_ENABLE_UFW=0
                shift
                ;;
            --no-fail2ban)
                OPT_ENABLE_FAIL2BAN=0
                shift
                ;;

            --no-bbr)
                OPT_ENABLE_BBR=0
                shift
                ;;
            --dns)
                [[ $# -ge 2 ]] || die "--dns requires a value"
                OPT_DNS_SERVERS="$2"
                shift 2
                ;;

            --no-shell-config)
                OPT_CONFIGURE_SHELL=0
                shift
                ;;

            --docker-log-size)
                [[ $# -ge 2 ]] || die "--docker-log-size requires a value"
                OPT_DOCKER_LOG_MAX_SIZE="$2"
                shift 2
                ;;
            --docker-log-files)
                [[ $# -ge 2 ]] || die "--docker-log-files requires a value"
                OPT_DOCKER_LOG_MAX_FILE="$2"
                shift 2
                ;;

            -v|--version)
                printf 'vps-init %s\n' "$VPS_INIT_VERSION"
                exit 0
                ;;
            -h|--help)
                print_usage
                exit 0
                ;;
            --)
                shift
                break
                ;;
            *)
                die "Unknown option: $1 (use --help for usage)"
                ;;
        esac
    done
}

validate_all_options() {
    # Fill default SSH port from current sshd config (fallback 22)
    if [[ -z "${OPT_SSH_PORT:-}" ]]; then
        OPT_SSH_PORT="$(detect_current_ssh_port)"
    fi

    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        validate_timezone "$OPT_TIMEZONE" || die "Invalid timezone: '${OPT_TIMEZONE}'"
        if [[ -n "$OPT_HOSTNAME" ]]; then
            validate_hostname "$OPT_HOSTNAME" || die "Invalid hostname: '${OPT_HOSTNAME}'"
        fi
        OPT_SWAP_MODE="$(normalize_swap_spec "$OPT_SWAP_MODE")" \
            || die "Invalid --swap value: '${OPT_SWAP_MODE}' (use auto, off, 1G, 2G, or MB 128-65536)"
    fi

    if [[ -n "$OPT_CREATE_USER" ]]; then
        validate_username "$OPT_CREATE_USER" || die "Invalid --user: '${OPT_CREATE_USER}'"
        if id "$OPT_CREATE_USER" >/dev/null 2>&1; then
            _sec_check_existing_user "$OPT_CREATE_USER"
        elif [[ "$MOD_SECURITY" -ne 1 ]]; then
            die "--user requires the security module to create a new account."
        elif [[ -z "$OPT_SSH_KEYS" ]]; then
            log_warn "No public key supplied. The new account will have no password. Keep using your current login."
        fi
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        validate_port "$OPT_SSH_PORT" || die "Invalid --ssh-port: '${OPT_SSH_PORT}'"
        if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then
            [[ -n "$OPT_CREATE_USER" && "$OPT_INSTALL_ROOT_KEY" == 0 ]] \
                || die "--disable-root-ssh needs --user and cannot be combined with --install-root-key."
        fi
        if [[ "$OPT_DISABLE_ROOT_SSH" == 1 || "$OPT_DISABLE_PASSWORD_AUTH" == 1 || "$OPT_INSTALL_ROOT_KEY" == 1 ]]; then
            [[ -n "$OPT_SSH_KEYS" ]] || die "SSH authentication changes require an explicit --ssh-key."
        fi
        if [[ -n "$OPT_SSH_KEYS" ]]; then
            [[ -n "$OPT_CREATE_USER" || "$OPT_INSTALL_ROOT_KEY" == 1 ]] \
                || die "Supply --user for --ssh-key or explicitly select --install-root-key."
            command -v ssh-keygen >/dev/null || die "Install openssh-client to verify public keys."
            local line has_any_valid=0
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
                [[ -z "$line" || "$line" == \#* ]] && continue
                validate_ssh_pubkey_line "$line" || die "Invalid SSH public key provided."
                has_any_valid=1
            done <<< "$OPT_SSH_KEYS"
            [[ "$has_any_valid" -eq 1 ]] || die "No valid SSH public key found in --ssh-key."
        fi
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            validate_ufw_ports_list "$OPT_UFW_PORTS" || die "Invalid --ufw-ports: '${OPT_UFW_PORTS}'"
        fi
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        validate_dns_list "$OPT_DNS_SERVERS" || die "Invalid --dns list: '${OPT_DNS_SERVERS}'"
    fi
    if [[ "$MOD_DOCKER" -eq 1 ]]; then
        [[ "$OPT_DOCKER_LOG_MAX_SIZE" =~ ^[1-9][0-9]{0,8}[kKmMgG]?$ ]] \
            || die "--docker-log-size requires a positive size such as 20m."
        [[ "$OPT_DOCKER_LOG_MAX_FILE" =~ ^[1-9][0-9]{0,8}$ ]] \
            || die "--docker-log-files requires a positive integer."
    fi
}

print_final_report() {
    local ip
    ip="$(detect_server_ip)"
    local login_user="${SUDO_USER:-root}"
    if [[ -n "$OPT_SSH_KEYS" ]]; then
        login_user="${OPT_CREATE_USER:-root}"
    fi

    printf '\n%s============================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%s VPS Initialization Complete (%s)%s\n' "$C_BOLD" "$VPS_INIT_VERSION" "$C_RESET"
    printf '%s============================================================%s\n' "$C_GREEN" "$C_RESET"

    local item
    for item in ${VPS_INIT_SUMMARY[@]+"${VPS_INIT_SUMMARY[@]}"}; do
        printf '  %s\n' "$item"
    done

    if [[ -n "${VPS_INIT_BACKUP_DIR:-}" && -d "${VPS_INIT_BACKUP_DIR:-}" ]]; then
        printf '  Backups  : %s\n' "$VPS_INIT_BACKUP_DIR"
    fi
    if [[ "${VPS_INIT_DRY_RUN:-0}" -eq 0 && -f "${VPS_INIT_LOG_FILE:-}" ]]; then
        printf '  Log File : %s\n' "$VPS_INIT_LOG_FILE"
    fi

    if [[ ${#VPS_INIT_WARNINGS[@]} -gt 0 ]]; then
        printf '\n%sWarnings:%s\n' "$C_YELLOW" "$C_RESET"
        local w
        for w in "${VPS_INIT_WARNINGS[@]}"; do
            printf '  - %s\n' "$w"
        done
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        printf '\n%sIMPORTANT - Verify SSH in a NEW terminal BEFORE closing this session:%s\n' "$C_CYAN" "$C_RESET"
        printf '  ssh -p %s %s@%s\n' "$OPT_SSH_PORT" "$login_user" "$ip"
    fi
    printf '\n'
}

main() {
    parse_args "$@"
    SSH_PORT_EXPLICIT=0
    if [[ -n "$OPT_SSH_PORT" ]]; then SSH_PORT_EXPLICIT=1; fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 && -z "$OPT_SSH_PORT" ]]; then
        die "Specify the tested --ssh-port explicitly when using --finalize-ssh-port."
    fi
    detect_os
    require_root

    # Ensure TUI title reflects runtime version & SSH port default is populated
    TUI_TITLE="VPS Init (${VPS_INIT_VERSION})"
    if [[ -z "${OPT_SSH_PORT:-}" ]]; then
        OPT_SSH_PORT="$(detect_current_ssh_port)"
    fi

    if [[ "$VPS_INIT_YES" -ne 1 ]]; then
        local previous_port="$OPT_SSH_PORT"
        run_interactive_ui
        if [[ "$OPT_SSH_PORT" != "$previous_port" ]]; then SSH_PORT_EXPLICIT=1; fi
    fi

    validate_all_options

    log_info "Starting VPS Init ${VPS_INIT_VERSION} on ${OS_PRETTY_NAME}..."
    if is_dry_run; then
        log_warn "DRY-RUN mode enabled: no changes will be written to the system."
    fi

    [[ "$MOD_SYSTEM" -eq 1 ]]   && run_module_system
    [[ "$MOD_SECURITY" -eq 1 ]] && run_module_security
    [[ "$MOD_NETWORK" -eq 1 ]]  && run_module_network
    [[ "$MOD_TOOLS" -eq 1 ]]    && run_module_tools
    [[ "$MOD_DOCKER" -eq 1 ]]   && run_module_docker

    print_final_report
}

# Only execute main when run directly (allows sourcing for unit tests)
if [[ "${VPS_INIT_TESTING:-0}" -ne 1 ]]; then
    main "$@"
fi
