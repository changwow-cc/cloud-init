# shellcheck shell=bash
# Module 02: Security hardening
# - Optional non-root sudo user (passwordless sudo validated via visudo)
# - SSH public key import (manual paste / CLI / env) with deduplication
# - Anti-lockout SSH hardening (00-vps-init.conf + Ubuntu ssh.socket support + sshd -t rollback)
# - UFW firewall with optional extra ports (80,443 only on initial enable)
# - Fail2ban enabled by default (synced with chosen SSH port, systemd backend on Debian 12+/Ubuntu 24.04)

_sec_get_home_dir() {
    local user="$1"
    if [[ "$user" == "root" ]]; then
        printf '/root\n'
        return 0
    fi
    local home=""
    home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)"
    if [[ -n "$home" ]]; then
        printf '%s\n' "$home"
    else
        printf '/home/%s\n' "$user"
    fi
}

_sec_check_existing_user() {
    local user="$1" uid shell
    [[ "$OPT_ALLOW_EXISTING_USER" == 1 ]] \
        || die "User '$user' already exists. Confirm the account before using --allow-existing-user (NOPASSWD sudo with security)."
    uid="$(id -u "$user")"
    shell="$(getent passwd "$user" | cut -d: -f7)"
    [[ "$uid" -ge 1000 && "$uid" -ne 65534 && -x "$shell" && "$shell" != */nologin && "$shell" != */false ]] \
        || die "Refusing to grant privileges to a system or non-login account: $user"
}

_sec_key_present() {
    local file="$1" key="$2" kind blob
    read -r kind blob _ <<< "$key"
    awk -v kind="$kind" -v blob="$blob" '
        $1 == kind && $2 == blob { found=1 }
        END { exit !found }
    ' "$file"
}

_sec_user_has_valid_key() {
    local file line
    file="$(_sec_get_home_dir "$1")/.ssh/authorized_keys"
    [[ -r "$file" && ! -L "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if validate_ssh_pubkey_line "$line" && _sec_key_present "$file" "$line"; then
            return 0
        fi
    done <<< "$OPT_SSH_KEYS"
    return 1
}

_sec_create_sudo_user() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    validate_username "$user" || die "Invalid username: ${user}"
    apt_install sudo

    if id "$user" >/dev/null 2>&1; then
        _sec_check_existing_user "$user"
        log_info "User '${user}' already exists; ensuring sudo group membership."
    else
        log_info "Creating user '${user}'..."
        run_cmd useradd -m -s /bin/bash "$user"
        log_ok "Created user '${user}'."
    fi

    run_cmd usermod -aG sudo "$user"

    local sudoers_file="/etc/sudoers.d/90-vps-init-${user}"
    local sudoers_content="${user} ALL=(ALL) NOPASSWD:ALL"

    if is_dry_run; then
        log_info "[dry-run] Write ${sudoers_file} and validate with visudo -cf"
    else
        local tmp
        tmp="$(mktemp)"
        printf '%s\n' "$sudoers_content" > "$tmp"
        chmod 0440 "$tmp"
        if ! visudo -cf "$tmp" >/dev/null 2>&1; then
            rm -f "$tmp"
            die "visudo validation failed for ${sudoers_file}."
        fi
        if [[ ! -f "$sudoers_file" ]] || ! cmp -s "$tmp" "$sudoers_file"; then
            backup_file "$sudoers_file"
            mv "$tmp" "$sudoers_file"
            chmod 0440 "$sudoers_file"
            log_ok "Configured passwordless sudo for '${user}'."
        else
            rm -f "$tmp"
            chmod 0440 "$sudoers_file"
            log_info "Sudoers entry for '${user}' already up to date."
        fi
    fi

    add_summary "SudoUser : ${user} (NOPASSWD sudo)"
}

_sec_install_keys_for_user() {
    local user="$1"
    local keys_raw="$2"
    [[ -z "$keys_raw" ]] && return 0

    local home
    home="$(_sec_get_home_dir "$user")"
    local ssh_dir="${home}/.ssh"
    local auth_file="${ssh_dir}/authorized_keys"

    if is_dry_run; then
        log_info "[dry-run] Install SSH public key(s) into ${auth_file}"
        return 0
    fi

    [[ -d "$home" && ! -L "$home" && ! -L "$ssh_dir" && ! -L "$auth_file" && ( ! -e "$auth_file" || -f "$auth_file" ) ]] \
        || die "Unsafe or missing home/SSH path for '$user'."
    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    local added=0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        validate_ssh_pubkey_line "$line" || die "Invalid SSH key for '$user'."
        if ! _sec_key_present "$auth_file" "$line"; then
            # Never add an unrestricted duplicate of a key with options.
            local kind blob
            read -r kind blob _ <<< "$line"
            if grep -Fq -- "$blob" "$auth_file"; then
                die "This key already occurs in a restricted or commented entry for '$user'. Review it manually."
            fi
            backup_file "$auth_file"
            if [[ -s "$auth_file" && -n "$(tail -c 1 "$auth_file")" ]]; then
                printf '\n' >> "$auth_file"
            fi
            printf '%s\n' "$line" >> "$auth_file"
            _sec_key_present "$auth_file" "$line" || die "Could not verify the installed key for '$user'."
            added=$(( added + 1 ))
        fi
    done <<< "$keys_raw"

    chown "${user}:" "$ssh_dir" "$auth_file"
    chmod 0700 "$ssh_dir"
    chmod 0600 "$auth_file"

    if (( added > 0 )); then
        log_ok "Added ${added} SSH public key(s) for '${user}'."
    else
        log_info "SSH public key(s) already present for '${user}'."
    fi
}

_sec_configure_ssh_keys() {
    [[ -z "${OPT_SSH_KEYS:-}" ]] && return 0

    if [[ -n "${OPT_CREATE_USER:-}" ]]; then
        _sec_install_keys_for_user "$OPT_CREATE_USER" "$OPT_SSH_KEYS"
    fi

    if [[ "$OPT_INSTALL_ROOT_KEY" == 1 ]]; then
        _sec_install_keys_for_user "root" "$OPT_SSH_KEYS"
    fi
}

UFW_WAS_ACTIVE=0
UFW_CHANGED=0
UFW_ENABLE_ATTEMPTED=0
UFW_ADDED=""
UFW_FILES=(/etc/ufw/user.rules /etc/ufw/user6.rules /etc/ufw/ufw.conf /etc/default/ufw)

_sec_ufw_state() {
    local status
    if ! command -v ufw >/dev/null 2>&1; then
        printf 'inactive\n'
        return
    fi
    status="$(LC_ALL=C ufw status 2>/dev/null)" || status=""
    case "$status" in
        'Status: active'*) printf 'active\n' ;;
        'Status: inactive'*) printf 'inactive\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

_sec_ufw_defaults() {
    [[ "$UFW_PORTS_EXPLICIT" == 0 ]] || return 0
    OPT_UFW_PORTS=""
    if [[ "$1" == inactive && "$OPT_FINALIZE_SSH_PORT" != 1 ]]; then
        OPT_UFW_PORTS="80,443"
    fi
}

_sec_begin_network_change() {
    local files=("$SSH_MAIN" "$SSH_DROPIN") status
    if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
        files+=("$SSH_SOCKET_FILE")
    fi
    if [[ "$OPT_ENABLE_UFW" == 1 ]]; then
        apt_install ufw
        files+=("${UFW_FILES[@]}")
        status="$(_sec_ufw_state)"
        case "$status" in
            active) UFW_WAS_ACTIVE=1 ;;
            inactive) UFW_WAS_ACTIVE=0 ;;
            *)
                is_dry_run || die "Cannot determine UFW state."
                log_warn "Cannot read UFW state in dry-run. Assuming active and preserving existing rules."
                UFW_WAS_ACTIVE=1 ;;
        esac
        _sec_ufw_defaults "$status"
        if ! is_dry_run; then
            UFW_ADDED="$(LC_ALL=C ufw show added)"
        fi
    fi
    if ! is_dry_run; then
        begin_config_change _ssh_recover "${files[@]}"
    fi
}

_sec_open_ssh_ports() {
    [[ "$OPT_ENABLE_UFW" == 1 ]] || return 0
    local port
    UFW_CHANGED=1
    for port in $SSH_PORTS; do
        # An active firewall may intentionally restrict the existing SSH port.
        # Do not silently broaden that rule to all sources.
        if [[ "$UFW_WAS_ACTIVE" == 1 && " $SSH_OLD_PORTS " == *" $port "* ]]; then
            log_info "Keeping existing UFW access policy for SSH $port/tcp."
        elif ! grep -Eq "^ufw (allow|limit) $port(/tcp)?( |$)" <<< "$UFW_ADDED"; then
            run_cmd ufw allow "$port/tcp" comment vps-init-ssh
        fi
    done
}

_sec_finish_ufw() {
    if [[ "$OPT_ENABLE_UFW" != 1 ]]; then
        add_summary "UFW      : unchanged (--no-ufw)"
        return 0
    fi
    local port item spec
    local allowed="" items=()
    for port in $SSH_PORTS; do allowed+="${allowed:+ }$port/tcp"; done
    if [[ "$UFW_WAS_ACTIVE" == 0 ]]; then
        run_cmd ufw default deny incoming
        run_cmd ufw default allow outgoing
    fi
    if [[ -n "$OPT_UFW_PORTS" ]]; then
        IFS=',' read -r -a items <<< "$OPT_UFW_PORTS"
        for item in "${items[@]}"; do
            spec="$(printf '%s' "$item" | xargs)"
            [[ -n "$spec" ]] || continue
            if [[ "$spec" == *[!0-9]* ]]; then
                validate_ufw_port_spec "$spec" || die "Invalid UFW port: $spec"
            else
                spec+="/tcp"
            fi
            [[ " $allowed " != *" $spec "* ]] || continue
            run_cmd ufw allow "$spec" comment vps-init
            allowed+=" $spec"
        done
    fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
        for port in $SSH_OLD_PORTS; do
            [[ " $allowed " != *" $port/tcp "* ]] || continue
            if grep -Eq "^ufw allow $port/tcp comment '?vps-init-ssh'?$" <<< "$UFW_ADDED"; then
                run_cmd ufw --force delete allow "$port/tcp"
            else
                log_warn "Check existing firewall rules for old port $port. Unmanaged rules are preserved."
            fi
        done
    fi
    if [[ "$UFW_WAS_ACTIVE" == 0 ]]; then
        UFW_ENABLE_ATTEMPTED=1
        run_cmd ufw --force enable
    fi
    if ! is_dry_run; then
        LC_ALL=C ufw status | grep -Fx 'Status: active' >/dev/null || die "UFW did not become active."
    fi
    add_summary "UFW      : enabled (SSH and extra ports: $allowed)"
}

_sec_configure_fail2ban() {
    if [[ "${OPT_ENABLE_FAIL2BAN:-1}" -ne 1 ]]; then
        log_info "Fail2ban disabled (--no-fail2ban)."
        add_summary "Fail2ban : unchanged (--no-fail2ban)"
        return 0
    fi

    apt_install fail2ban
    if has_systemd; then
        # Required on Debian 12+ / Ubuntu 24.04 where /var/log/auth.log is absent by default
        apt_install python3-systemd || log_warn "Could not install python3-systemd; Fail2ban will fall back if needed."
    fi

    local ssh_port="${SSH_PORTS// /,}"
    local backend="auto"
    if has_systemd; then
        if is_dry_run || python3 -c "import systemd.journal" >/dev/null 2>&1; then
            backend="systemd"
        fi
    fi

    local jail_file="/etc/fail2ban/jail.d/99-vps-init.local"
    local jail_content
    jail_content="# Managed by vps-init (${VPS_INIT_VERSION})
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
backend = ${backend}

[sshd]
enabled = true
port = ${ssh_port}"

    write_managed_file "$jail_file" 0644 "$jail_content"

    if has_systemd; then
        run_cmd systemctl enable fail2ban
        run_cmd systemctl restart fail2ban
    elif command -v service >/dev/null 2>&1; then
        run_cmd service fail2ban restart || true
    fi

    log_ok "Fail2ban enabled (sshd port=${ssh_port}, backend=${backend})."
    add_summary "Fail2ban : enabled (sshd port ${ssh_port}, backend=${backend})"
}

run_module_security() {
    log_step "Module 2/5: Security Hardening"
    _ssh_prepare
    _sec_create_sudo_user
    _sec_configure_ssh_keys
    _sec_begin_network_change
    _sec_open_ssh_ports
    _ssh_apply
    _sec_finish_ufw
    if ! is_dry_run; then commit_config_change; fi
    _sec_configure_fail2ban
}
