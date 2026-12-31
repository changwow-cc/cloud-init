# shellcheck shell=bash
# Interactive TUI (whiptail graphical checklists/inputboxes with safe /dev/tty handling
# and graceful pure-text fallback when whiptail is unavailable)

TUI_TITLE="VPS Init (${VPS_INIT_VERSION})"
TUI_HEIGHT=20
TUI_WIDTH=74

has_tty() {
    [[ -r /dev/tty && -w /dev/tty ]]
}

can_use_whiptail() {
    has_tty && command -v whiptail >/dev/null 2>&1 && [[ "${TERM:-dumb}" != "dumb" ]]
}

ensure_whiptail_if_possible() {
    if can_use_whiptail; then
        return 0
    fi
    if ! has_tty || [[ "${TERM:-dumb}" == "dumb" ]]; then
        return 1
    fi
    # On Debian/Ubuntu, whiptail is normally preinstalled. Attempt install if root & not dry-run.
    if [[ "${EUID:-$(id -u)}" -eq 0 ]] && ! is_dry_run && command -v apt-get >/dev/null 2>&1; then
        log_info "whiptail not found; installing whiptail for graphical TUI..."
        apt_install whiptail || true
    fi
    can_use_whiptail
}

# Wrapper so whiptail works reliably even when executed via `curl ... | sudo bash`
_whiptail() {
    whiptail --title "$TUI_TITLE" "$@" </dev/tty 3>&1 1>/dev/tty 2>&3
}

_tui_msgbox() {
    local msg="$1"
    _whiptail --msgbox "$msg" 12 "$TUI_WIDTH"
}

_tui_cancel_abort() {
    log_warn "Operation cancelled by user."
    exit 0
}

# --- Whiptail graphical wizard ---
run_whiptail_wizard() {
    local selection=""
    local val=""

    # 1. Module checklist
    local st_sys="OFF" st_sec="OFF" st_net="OFF" st_tools="OFF" st_docker="OFF"
    [[ "$MOD_SYSTEM" -eq 1 ]] && st_sys="ON"
    [[ "$MOD_SECURITY" -eq 1 ]] && st_sec="ON"
    [[ "$MOD_NETWORK" -eq 1 ]] && st_net="ON"
    [[ "$MOD_TOOLS" -eq 1 ]] && st_tools="ON"
    [[ "$MOD_DOCKER" -eq 1 ]] && st_docker="ON"

    selection="$(_whiptail --checklist \
        "Select initialization modules (Space: toggle, Enter: confirm, Esc: cancel):\nSystem: ${OS_PRETTY_NAME}" \
        "$TUI_HEIGHT" "$TUI_WIDTH" 6 \
        "system"   "System base (APT upgrade, UTC timezone, hostname, Swap)" "$st_sys" \
        "security" "Security (SSH port/keys, sudo user, UFW, Fail2ban)" "$st_sec" \
        "network"  "Network tuning (BBR + fq, sysctl TCP, optional DNS)" "$st_net" \
        "tools"    "Common CLI tools & lightweight Bash / vim / tmux" "$st_tools" \
        "docker"   "Docker Engine + Compose v2 + log rotation" "$st_docker")" \
        || _tui_cancel_abort

    MOD_SYSTEM=0; MOD_SECURITY=0; MOD_NETWORK=0; MOD_TOOLS=0; MOD_DOCKER=0
    [[ "$selection" == *'"system"'* ]] && MOD_SYSTEM=1
    [[ "$selection" == *'"security"'* ]] && MOD_SECURITY=1
    [[ "$selection" == *'"network"'* ]] && MOD_NETWORK=1
    [[ "$selection" == *'"tools"'* ]] && MOD_TOOLS=1
    [[ "$selection" == *'"docker"'* ]] && MOD_DOCKER=1

    if (( MOD_SYSTEM + MOD_SECURITY + MOD_NETWORK + MOD_TOOLS + MOD_DOCKER == 0 )); then
        _tui_msgbox "No modules selected. Nothing to do."
        exit 0
    fi

    # 2. System base options
    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "Timezone (default: UTC, e.g. UTC, Etc/UTC, America/Los_Angeles):" \
                11 "$TUI_WIDTH" "$OPT_TIMEZONE")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            [[ -z "$val" ]] && val="UTC"
            if validate_timezone "$val"; then
                OPT_TIMEZONE="$val"
                break
            fi
            _tui_msgbox "Invalid timezone: '${val}'. Please enter a valid tzdata name (e.g. UTC)."
        done

        local cur_hn
        cur_hn="$(hostname 2>/dev/null || printf 'unknown')"
        while true; do
            val="$(_whiptail --inputbox \
                "Hostname (leave empty to keep current: ${cur_hn}):" \
                11 "$TUI_WIDTH" "$OPT_HOSTNAME")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if [[ -z "$val" ]] || validate_hostname "$val"; then
                OPT_HOSTNAME="$val"
                break
            fi
            _tui_msgbox "Invalid hostname: '${val}'. Use letters, digits, and hyphens (1-63 chars)."
        done

        local sw_auto="OFF" sw_1g="OFF" sw_2g="OFF" sw_4g="OFF" sw_off="OFF"
        case "$OPT_SWAP_MODE" in
            auto) sw_auto="ON" ;;
            1024) sw_1g="ON" ;;
            2048) sw_2g="ON" ;;
            4096) sw_4g="ON" ;;
            off)  sw_off="ON" ;;
            *)    sw_auto="ON" ;;
        esac
        val="$(_whiptail --radiolist \
            "Swap file strategy (skipped automatically if swap already exists):" \
            16 "$TUI_WIDTH" 5 \
            "auto" "Automatic based on RAM (recommended)" "$sw_auto" \
            "1024" "1 GB swapfile" "$sw_1g" \
            "2048" "2 GB swapfile" "$sw_2g" \
            "4096" "4 GB swapfile" "$sw_4g" \
            "off"  "Do not create swapfile" "$sw_off")" || _tui_cancel_abort
        OPT_SWAP_MODE="$val"
    fi

    # 3. Security options (SSH, UFW and Fail2ban)
    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "SSH Port (1-65535).\nCurrent SSH listeners stay active during migration." \
                12 "$TUI_WIDTH" "$OPT_SSH_PORT")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if validate_port "$val"; then
                OPT_SSH_PORT="$val"
                break
            fi
            _tui_msgbox "Invalid SSH port: '${val}'. Enter a number between 1 and 65535."
        done

        while true; do
            while true; do
                val="$(_whiptail --inputbox \
                    "Create a non-root sudo user (optional, leave empty to skip, e.g. ops):" \
                    11 "$TUI_WIDTH" "$OPT_CREATE_USER")" || _tui_cancel_abort
                val="$(printf '%s' "$val" | xargs)"
                if [[ -z "$val" ]] || validate_username "$val"; then
                    OPT_CREATE_USER="$val"
                    break
                fi
                _tui_msgbox "Invalid username: '${val}'. Use lowercase letters/digits/_/- (not 'root')."
            done

            OPT_SSH_KEYS="$(_whiptail --inputbox \
                "Paste a plain OpenSSH public key (optional).\nFor root only, also select root_key on the next screen." \
                13 "$TUI_WIDTH" "$OPT_SSH_KEYS")" || _tui_cancel_abort

            local st_ufw="OFF" st_f2b="OFF" st_nopw="OFF" st_noroot="OFF" st_rootkey="OFF"
            [[ "$OPT_INSTALL_ROOT_KEY" -eq 1 ]] && st_rootkey="ON"
            [[ "$OPT_ENABLE_UFW" -eq 1 ]] && st_ufw="ON"
            [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && st_f2b="ON"
            [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && st_nopw="ON"
            [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && st_noroot="ON"

            selection="$(_whiptail --checklist \
                "Security hardening options (Space: toggle):" \
                18 "$TUI_WIDTH" 5 \
                "ufw"         "Enable UFW firewall (auto-allows SSH port ${OPT_SSH_PORT})" "$st_ufw" \
                "fail2ban"    "Install & enable Fail2ban (protects SSH port ${OPT_SSH_PORT})" "$st_f2b" \
                "root_key"    "Also install the supplied public key for root" "$st_rootkey" \
                "no_password" "Disable passwords (test supplied key first)" "$st_nopw" \
                "no_root_ssh" "Completely disable root SSH login (requires sudo user + key)" "$st_noroot")" \
                || _tui_cancel_abort

            OPT_ENABLE_UFW=0; OPT_ENABLE_FAIL2BAN=0; OPT_DISABLE_PASSWORD_AUTH=0; OPT_DISABLE_ROOT_SSH=0; OPT_INSTALL_ROOT_KEY=0
            [[ "$selection" == *'"root_key"'* ]] && OPT_INSTALL_ROOT_KEY=1
            [[ "$selection" == *'"ufw"'* ]] && OPT_ENABLE_UFW=1
            [[ "$selection" == *'"fail2ban"'* ]] && OPT_ENABLE_FAIL2BAN=1
            [[ "$selection" == *'"no_password"'* ]] && OPT_DISABLE_PASSWORD_AUTH=1
            [[ "$selection" == *'"no_root_ssh"'* ]] && OPT_DISABLE_ROOT_SSH=1

            if validate_ssh_options; then break; fi
            _tui_msgbox "$SSH_OPTION_ERROR"
        done
        if ! is_dry_run; then _ssh_check_session; fi

        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            _sec_ufw_defaults "$(_sec_ufw_state)"
            while true; do
                val="$(_whiptail --inputbox \
                    "Additional ports open to all sources (e.g. 80,443).\nLeave empty to add no extra rules." \
                    12 "$TUI_WIDTH" "$OPT_UFW_PORTS")" || _tui_cancel_abort
                val="$(printf '%s' "$val" | xargs)"
                if validate_ufw_ports_list "$val"; then
                    _ui_set_ufw_ports "$val"
                    break
                fi
                _tui_msgbox "Invalid port list: '${val}'. Use comma-separated ports like 80,443,8080/tcp."
            done
        fi
    fi

    # 4. Network options
    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        while true; do
            val="$(_whiptail --inputbox \
                "Custom DNS servers (optional, comma-separated, e.g. 1.1.1.1,8.8.8.8).\nLeave empty to keep provider DNS:" \
                12 "$TUI_WIDTH" "$OPT_DNS_SERVERS")" || _tui_cancel_abort
            val="$(printf '%s' "$val" | xargs)"
            if validate_dns_list "$val"; then
                OPT_DNS_SERVERS="$val"
                break
            fi
            _tui_msgbox "Invalid DNS IP list: '${val}'. Enter valid IPv4/IPv6 addresses separated by commas."
        done
    fi

    if _ui_existing_user_needs_consent; then
        _whiptail --defaultno --yesno "Account $OPT_CREATE_USER exists. Allow changes including passwordless sudo (security) or Docker access (docker)?" 12 "$TUI_WIDTH" || _tui_cancel_abort
        OPT_ALLOW_EXISTING_USER=1
    fi

    # 5. Final confirmation summary
    local summary
    summary="$(format_plan_summary)"
    if ! _whiptail --yesno "${summary}\n\nProceed with initialization?" 22 "$TUI_WIDTH"; then
        _tui_cancel_abort
    fi
}

# --- Pure-text fallback wizard (if whiptail is unavailable) ---
_prompt_line() {
    local prompt="$1"
    local default="$2"
    local reply=""
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >/dev/tty
    else
        printf '%s: ' "$prompt" >/dev/tty
    fi
    IFS= read -r reply </dev/tty || _tui_cancel_abort
    if [[ -z "$reply" ]]; then
        printf '%s\n' "$default"
    else
        printf '%s\n' "$reply"
    fi
}

_prompt_yn() {
    local prompt="$1"
    local default="$2" # y or n
    local hint="y/N"
    [[ "$default" == "y" ]] && hint="Y/n"
    local reply=""
    printf '%s (%s): ' "$prompt" "$hint" >/dev/tty
    IFS= read -r reply </dev/tty || _tui_cancel_abort
    reply="$(printf '%s' "$reply" | tr '[:upper:]' '[:lower:]')"
    [[ -z "$reply" ]] && reply="$default"
    [[ "$reply" == "y" || "$reply" == "yes" ]]
}

run_text_wizard() {
    log_warn "whiptail not available; falling back to text interactive mode."
    printf '\n=== %s (%s) ===\n' "$TUI_TITLE" "$OS_PRETTY_NAME" >/dev/tty

    _prompt_yn "Run [1] System base (APT, UTC timezone, hostname, Swap)?" "$( [[ "$MOD_SYSTEM" -eq 1 ]] && echo y || echo n )" && MOD_SYSTEM=1 || MOD_SYSTEM=0
    _prompt_yn "Run [2] Security (SSH port/keys, sudo user, UFW, Fail2ban)?" "$( [[ "$MOD_SECURITY" -eq 1 ]] && echo y || echo n )" && MOD_SECURITY=1 || MOD_SECURITY=0
    _prompt_yn "Run [3] Network tuning (BBR + fq, sysctl TCP, optional DNS)?" "$( [[ "$MOD_NETWORK" -eq 1 ]] && echo y || echo n )" && MOD_NETWORK=1 || MOD_NETWORK=0
    _prompt_yn "Run [4] Common tools & lightweight Bash/vim/tmux?" "$( [[ "$MOD_TOOLS" -eq 1 ]] && echo y || echo n )" && MOD_TOOLS=1 || MOD_TOOLS=0
    _prompt_yn "Run [5] Docker Engine + Compose v2?" "$( [[ "$MOD_DOCKER" -eq 1 ]] && echo y || echo n )" && MOD_DOCKER=1 || MOD_DOCKER=0

    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        local tz
        while true; do
            tz="$(_prompt_line "Timezone" "$OPT_TIMEZONE")"
            validate_timezone "$tz" && { OPT_TIMEZONE="$tz"; break; }
            printf 'Invalid timezone: %s\n' "$tz" >/dev/tty
        done
        OPT_HOSTNAME="$(_prompt_line "Hostname (empty = keep current)" "$OPT_HOSTNAME")"
        local sw
        while true; do
            sw="$(_prompt_line "Swap (auto | off | 1G | 2G | 2048)" "$OPT_SWAP_MODE")"
            if sw="$(normalize_swap_spec "$sw")"; then
                OPT_SWAP_MODE="$sw"
                break
            fi
            printf 'Invalid swap value.\n' >/dev/tty
        done
    fi

    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        local port
        while true; do
            port="$(_prompt_line "SSH port (auto-allowed in UFW & Fail2ban)" "$OPT_SSH_PORT")"
            validate_port "$port" && { OPT_SSH_PORT="$port"; break; }
            printf 'Invalid port: %s\n' "$port" >/dev/tty
        done
        while true; do
            local usr
            while true; do
                usr="$(_prompt_line "Create non-root sudo user (empty = skip)" "$OPT_CREATE_USER")"
                if [[ -z "$usr" ]] || validate_username "$usr"; then
                    OPT_CREATE_USER="$usr"
                    break
                fi
                printf 'Invalid username: %s\n' "$usr" >/dev/tty
            done
            OPT_SSH_KEYS="$(_prompt_line "SSH public key (type - to skip)" "$OPT_SSH_KEYS")"
            [[ "$OPT_SSH_KEYS" == - ]] && OPT_SSH_KEYS=""
            if [[ -n "$OPT_SSH_KEYS" ]]; then
                _prompt_yn "Install the public key for root?" "$( [[ "$OPT_INSTALL_ROOT_KEY" -eq 1 ]] && echo y || echo n )" && OPT_INSTALL_ROOT_KEY=1 || OPT_INSTALL_ROOT_KEY=0
            else
                OPT_INSTALL_ROOT_KEY=0
            fi
            _prompt_yn "Disable SSH passwords (test the supplied key first)?" "$( [[ "$OPT_DISABLE_PASSWORD_AUTH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_PASSWORD_AUTH=1 || OPT_DISABLE_PASSWORD_AUTH=0
            _prompt_yn "Completely disable root SSH login?" "$( [[ "$OPT_DISABLE_ROOT_SSH" -eq 1 ]] && echo y || echo n )" && OPT_DISABLE_ROOT_SSH=1 || OPT_DISABLE_ROOT_SSH=0
            if validate_ssh_options; then break; fi
            printf '%s\n' "$SSH_OPTION_ERROR" >/dev/tty
        done
        if ! is_dry_run; then _ssh_check_session; fi
        _prompt_yn "Enable UFW firewall?" "$( [[ "$OPT_ENABLE_UFW" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_UFW=1 || OPT_ENABLE_UFW=0
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            _sec_ufw_defaults "$(_sec_ufw_state)"
            local ports
            while true; do
                ports="$(_prompt_line "Extra UFW ports open to all (type - for none)" "$OPT_UFW_PORTS")"
                [[ "$ports" == - ]] && ports=""
                validate_ufw_ports_list "$ports" && { _ui_set_ufw_ports "$ports"; break; }
                printf 'Invalid port list.\n' >/dev/tty
            done
        fi
        _prompt_yn "Install & enable Fail2ban?" "$( [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && echo y || echo n )" && OPT_ENABLE_FAIL2BAN=1 || OPT_ENABLE_FAIL2BAN=0
    fi

    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        local dns
        while true; do
            dns="$(_prompt_line "Custom DNS servers (comma-separated, empty = keep default)" "$OPT_DNS_SERVERS")"
            validate_dns_list "$dns" && { OPT_DNS_SERVERS="$dns"; break; }
            printf 'Invalid DNS IP list.\n' >/dev/tty
        done
    fi

    if _ui_existing_user_needs_consent; then
        _prompt_yn "Modify existing $OPT_CREATE_USER including passwordless sudo (security) or Docker access (docker)?" n || _tui_cancel_abort
        OPT_ALLOW_EXISTING_USER=1
    fi
    printf '\n%s\n\n' "$(format_plan_summary)" >/dev/tty
    _prompt_yn "Proceed with initialization?" "y" || _tui_cancel_abort
}

_ui_set_ufw_ports() {
    # Accepting a suggested default must not count as an explicit request
    # to open web ports if UFW becomes active before the actual change.
    if [[ -z "$1" || "$1" != "$OPT_UFW_PORTS" ]]; then UFW_PORTS_EXPLICIT=1; fi
    OPT_UFW_PORTS="$1"
}

_ui_existing_user_needs_consent() {
    [[ -n "$OPT_CREATE_USER" && "$OPT_ALLOW_EXISTING_USER" != 1 ]] && validate_username "$OPT_CREATE_USER" && id "$OPT_CREATE_USER" >/dev/null 2>&1
}

run_interactive_ui() {
    if ! has_tty; then
        die "No TTY available for interactive mode. Re-run with --yes / -y for non-interactive execution."
    fi
    if ensure_whiptail_if_possible; then
        run_whiptail_wizard
    else
        run_text_wizard
    fi
}

format_plan_summary() {
    local mods=()
    [[ "$MOD_SYSTEM" -eq 1 ]] && mods+=("system")
    [[ "$MOD_SECURITY" -eq 1 ]] && mods+=("security")
    [[ "$MOD_NETWORK" -eq 1 ]] && mods+=("network")
    [[ "$MOD_TOOLS" -eq 1 ]] && mods+=("tools")
    [[ "$MOD_DOCKER" -eq 1 ]] && mods+=("docker")

    local out=""
    out+="Execution Plan (${OS_PRETTY_NAME}):"
    [[ "${VPS_INIT_DRY_RUN:-0}" -eq 1 ]] && out+="\n  Mode      : DRY-RUN (no system changes)"
    out+="\n  Modules   : ${mods[*]:-none}"
    if [[ "$MOD_SYSTEM" -eq 1 ]]; then
        out+="\n  System    : TZ=${OPT_TIMEZONE}, Hostname=${OPT_HOSTNAME:-<keep>}, Swap=${OPT_SWAP_MODE}"
    fi
    if [[ "$MOD_SECURITY" -eq 1 ]]; then
        local ufw_desc="off"
        if [[ "$OPT_ENABLE_UFW" -eq 1 ]]; then
            ufw_desc="ON (SSH:${OPT_SSH_PORT}/tcp${OPT_UFW_PORTS:+, ${OPT_UFW_PORTS}})"
        fi
        local f2b_desc="off"
        [[ "$OPT_ENABLE_FAIL2BAN" -eq 1 ]] && f2b_desc="ON (SSH:${OPT_SSH_PORT})"
        out+="\n  SSH       : Port=${OPT_SSH_PORT}, User=${OPT_CREATE_USER:-<none>}, Key=$( [[ -n "$OPT_SSH_KEYS" ]] && echo provided || echo existing )"
        out+="\n  Auth      : DisablePass=$OPT_DISABLE_PASSWORD_AUTH, DisableRoot=$OPT_DISABLE_ROOT_SSH, RootKey=$OPT_INSTALL_ROOT_KEY"
        out+="\n  Access    : FinalizePort=$OPT_FINALIZE_SSH_PORT, ExistingUser=$OPT_ALLOW_EXISTING_USER"
        out+="\n  Firewall  : UFW=${ufw_desc}, Fail2ban=${f2b_desc}"
    fi
    if [[ "$MOD_NETWORK" -eq 1 ]]; then
        out+="\n  Network   : BBR=$( [[ "$OPT_ENABLE_BBR" -eq 1 ]] && echo ON || echo off ), DNS=${OPT_DNS_SERVERS:-<keep>}"
    fi
    if [[ "$MOD_TOOLS" -eq 1 ]]; then
        out+="\n  Tools     : Core CLI + lightweight Bash/vim/tmux (no Zsh)"
    fi
    if [[ "$MOD_DOCKER" -eq 1 ]]; then
        out+="\n  Docker    : Docker CE + Compose v2 (log max ${OPT_DOCKER_LOG_MAX_SIZE} x ${OPT_DOCKER_LOG_MAX_FILE})"
    fi
    printf '%b' "$out"
}
