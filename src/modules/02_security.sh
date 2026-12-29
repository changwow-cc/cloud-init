# shellcheck shell=bash
# Module 02: Security hardening
# - Optional non-root sudo user (passwordless sudo validated via visudo)
# - SSH public key import (manual paste / CLI / env) with deduplication
# - Anti-lockout SSH hardening (00-vps-init.conf + Ubuntu ssh.socket support + sshd -t rollback)
# - UFW firewall enabled by default (auto-allows chosen SSH port + default 80,443)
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

_sec_user_has_valid_key() {
    local user="$1"
    local home
    home="$(_sec_get_home_dir "$user")"
    local auth_file="${home}/.ssh/authorized_keys"

    if [[ -r "$auth_file" ]]; then
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            if validate_ssh_pubkey_line "$line"; then
                return 0
            fi
        done < "$auth_file"
    fi

    # In dry-run mode, if user passed a valid key that would be written to this user, count it
    if is_dry_run && [[ -n "${OPT_SSH_KEYS:-}" ]]; then
        local kline
        while IFS= read -r kline || [[ -n "$kline" ]]; do
            if validate_ssh_pubkey_line "$kline"; then
                return 0
            fi
        done <<< "$OPT_SSH_KEYS"
    fi

    return 1
}

_sec_create_sudo_user() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    validate_username "$user" || die "Invalid username: ${user}"
    apt_install sudo

    if id "$user" >/dev/null 2>&1; then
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

    mkdir -p "$ssh_dir"
    chmod 0700 "$ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    local added=0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if ! validate_ssh_pubkey_line "$line"; then
            log_warn "Skipping invalid SSH public key line."
            continue
        fi
        if ! grep -Fqx "$line" "$auth_file"; then
            backup_file "$auth_file"
            printf '%s\n' "$line" >> "$auth_file"
            added=$(( added + 1 ))
        fi
    done <<< "$keys_raw"

    chown -R "${user}:${user}" "$ssh_dir"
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

    # Install for root as well unless root SSH is explicitly disabled with a valid sudo user
    if [[ "${OPT_DISABLE_ROOT_SSH:-0}" -ne 1 || -z "${OPT_CREATE_USER:-}" ]]; then
        _sec_install_keys_for_user "root" "$OPT_SSH_KEYS"
    fi
}

_sec_find_sshd_bin() {
    if command -v sshd >/dev/null 2>&1; then
        command -v sshd
    elif [[ -x /usr/sbin/sshd ]]; then
        printf '/usr/sbin/sshd\n'
    elif [[ -x /sbin/sshd ]]; then
        printf '/sbin/sshd\n'
    fi
}

_sec_sshd_supports_kbd_interactive() {
    # OpenSSH 8.7+ replaced ChallengeResponseAuthentication with KbdInteractiveAuthentication
    local sshd_bin
    sshd_bin="$(_sec_find_sshd_bin)"
    if [[ -n "$sshd_bin" ]]; then
        if "$sshd_bin" -T 2>/dev/null | grep -qi '^kbdinteractiveauthentication '; then
            return 0
        fi
    fi
    return 1
}

_sec_ensure_sshd_include() {
    local main_cfg="/etc/ssh/sshd_config"
    [[ -f "$main_cfg" ]] || return 0

    if grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$main_cfg"; then
        return 0
    fi

    if is_dry_run; then
        log_info "[dry-run] Prepend 'Include /etc/ssh/sshd_config.d/*.conf' to ${main_cfg}"
        return 0
    fi

    backup_file "$main_cfg"
    local tmp
    tmp="$(mktemp)"
    {
        printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
        cat "$main_cfg"
    } > "$tmp"
    mv "$tmp" "$main_cfg"
    chmod 0644 "$main_cfg"
    log_ok "Enabled /etc/ssh/sshd_config.d/*.conf include in ${main_cfg}."
}

_sec_configure_ssh_socket_if_needed() {
    local port="$1"
    has_systemd || return 0

    local socket_active=0
    if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        socket_active=1
    fi
    [[ "$socket_active" -eq 1 ]] || return 0

    log_info "Detected systemd ssh.socket activation; configuring override for port ${port}..."
    local override_file="/etc/systemd/system/ssh.socket.d/override.conf"
    local override_content
    override_content="[Socket]
ListenStream=
ListenStream=${port}"

    write_managed_file "$override_file" 0644 "$override_content"
    run_cmd systemctl daemon-reload
    run_cmd systemctl restart ssh.socket
    log_ok "Updated ssh.socket to listen on port ${port}."
}

_sec_configure_sshd() {
    local sshd_bin
    sshd_bin="$(_sec_find_sshd_bin)"
    if ! is_dry_run && [[ -z "$sshd_bin" && ! -f /etc/ssh/sshd_config ]]; then
        log_warn "OpenSSH server not found; skipping SSH hardening."
        return 0
    fi

    local port="${OPT_SSH_PORT:-22}"
    validate_port "$port" || die "Invalid SSH port: ${port}"

    local has_user_key=0
    local has_root_key=0
    if [[ -n "${OPT_CREATE_USER:-}" ]] && _sec_user_has_valid_key "$OPT_CREATE_USER"; then
        has_user_key=1
    fi
    if _sec_user_has_valid_key "root"; then
        has_root_key=1
    fi

    # Anti-lockout check 1: PermitRootLogin
    local permit_root="prohibit-password"
    if [[ "${OPT_DISABLE_ROOT_SSH:-0}" -eq 1 ]]; then
        if [[ -n "${OPT_CREATE_USER:-}" && "$has_user_key" -eq 1 ]]; then
            permit_root="no"
        else
            log_warn "Anti-lockout: refusing to disable root SSH (requires sudo user with valid SSH key). Keeping PermitRootLogin prohibit-password."
            permit_root="prohibit-password"
        fi
    fi

    # Anti-lockout check 2: PasswordAuthentication
    local password_auth="yes"
    if [[ "${OPT_DISABLE_PASSWORD_AUTH:-1}" -eq 1 ]]; then
        local can_login_with_key=0
        if [[ "$has_user_key" -eq 1 ]]; then
            can_login_with_key=1
        elif [[ "$permit_root" != "no" && "$has_root_key" -eq 1 ]]; then
            can_login_with_key=1
        fi

        if [[ "$can_login_with_key" -eq 1 ]]; then
            password_auth="no"
        else
            log_warn "Anti-lockout: NO valid SSH public key confirmed for login user(s). Keeping PasswordAuthentication yes!"
            password_auth="yes"
        fi
    fi

    # If PermitRootLogin is prohibit-password while password_auth had to stay yes and root has no key,
    # allow root password login if no non-root sudo user exists, preventing lockout on fresh root-only VPS
    if [[ "$password_auth" == "yes" && "$has_root_key" -eq 0 && -z "${OPT_CREATE_USER:-}" ]]; then
        permit_root="yes"
        log_warn "Anti-lockout: fresh root-only VPS without SSH key; keeping PermitRootLogin yes until a key is added."
    fi

    _sec_ensure_sshd_include

    local kbd_directive="ChallengeResponseAuthentication"
    if _sec_sshd_supports_kbd_interactive; then
        kbd_directive="KbdInteractiveAuthentication"
    fi

    # 00- prefix ensures first-match-wins overrides vendor cloud-init drop-ins (e.g. 50-cloud-init.conf)
    local dropin="/etc/ssh/sshd_config.d/00-vps-init.conf"
    local cfg_content
    cfg_content="# Managed by vps-init (${VPS_INIT_VERSION})
Port ${port}
PubkeyAuthentication yes
PasswordAuthentication ${password_auth}
${kbd_directive} ${password_auth}
PermitRootLogin ${permit_root}
MaxAuthTries 4
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no"

    local had_prev=0
    local prev_tmp=""
    if ! is_dry_run && [[ -f "$dropin" ]]; then
        had_prev=1
        prev_tmp="$(mktemp)"
        cp -a "$dropin" "$prev_tmp"
    fi

    write_managed_file "$dropin" 0644 "$cfg_content"

    if ! is_dry_run; then
        # Ensure privilege separation directory exists before sshd -t
        mkdir -p /run/sshd
        if [[ -n "$sshd_bin" ]] && ! "$sshd_bin" -t 2>/dev/null; then
            log_error "sshd -t configuration test FAILED! Rolling back ${dropin}..."
            if [[ "$had_prev" -eq 1 && -f "$prev_tmp" ]]; then
                mv "$prev_tmp" "$dropin"
            else
                rm -f "$dropin"
            fi
            die "Aborted SSH reconfiguration to protect active access."
        fi
        [[ -n "$prev_tmp" ]] && rm -f "$prev_tmp"
    else
        log_info "[dry-run] Validate with sshd -t"
    fi

    _sec_configure_ssh_socket_if_needed "$port"

    # Restart/reload SSH daemon
    if has_systemd; then
        if systemctl list-unit-files ssh.service >/dev/null 2>&1; then
            run_cmd systemctl reload-or-restart ssh.service
        elif systemctl list-unit-files sshd.service >/dev/null 2>&1; then
            run_cmd systemctl reload-or-restart sshd.service
        fi
    elif command -v service >/dev/null 2>&1; then
        run_cmd service ssh restart || run_cmd service sshd restart || true
    fi

    log_ok "OpenSSH configured (Port=${port}, PasswordAuth=${password_auth}, PermitRootLogin=${permit_root})."
    add_summary "SSH      : Port ${port} | PasswordAuth=${password_auth} | PermitRootLogin=${permit_root}"
}

_sec_configure_ufw() {
    if [[ "${OPT_ENABLE_UFW:-1}" -ne 1 ]]; then
        log_info "UFW firewall disabled (--no-ufw)."
        add_summary "UFW      : disabled"
        return 0
    fi

    apt_install ufw

    local ssh_port="${OPT_SSH_PORT:-22}"
    validate_port "$ssh_port" || die "Invalid SSH port for UFW: ${ssh_port}"

    log_info "Configuring UFW rules (SSH ${ssh_port}/tcp + extra ports: ${OPT_UFW_PORTS:-none})..."

    run_cmd ufw default deny incoming
    run_cmd ufw default allow outgoing

    # Always allow chosen SSH port FIRST before enabling UFW
    run_cmd ufw allow "${ssh_port}/tcp" comment "SSH (vps-init)"

    local allowed_list=("${ssh_port}/tcp")
    if [[ -n "${OPT_UFW_PORTS:-}" ]]; then
        local ufw_items=()
        IFS=',' read -r -a ufw_items <<< "$OPT_UFW_PORTS"
        local item spec
        for item in "${ufw_items[@]}"; do
            item="$(printf '%s' "$item" | xargs)"
            [[ -z "$item" ]] && continue
            validate_ufw_port_spec "$item" || die "Invalid UFW port spec: ${item}"
            if [[ "$item" =~ ^[0-9]+$ ]]; then
                spec="${item}/tcp"
            else
                spec="$item"
            fi
            run_cmd ufw allow "$spec" comment "vps-init"
            allowed_list+=("$spec")
        done
    fi

    run_cmd ufw --force enable
    log_ok "UFW enabled. Allowed incoming: ${allowed_list[*]}"
    add_summary "UFW      : enabled (allowed: ${allowed_list[*]})"
}

_sec_configure_fail2ban() {
    if [[ "${OPT_ENABLE_FAIL2BAN:-1}" -ne 1 ]]; then
        log_info "Fail2ban disabled (--no-fail2ban)."
        add_summary "Fail2ban : disabled"
        return 0
    fi

    apt_install fail2ban
    if has_systemd; then
        # Required on Debian 12+ / Ubuntu 24.04 where /var/log/auth.log is absent by default
        apt_install python3-systemd || log_warn "Could not install python3-systemd; Fail2ban will fall back if needed."
    fi

    local ssh_port="${OPT_SSH_PORT:-22}"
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
    _sec_create_sudo_user
    _sec_configure_ssh_keys
    _sec_configure_sshd
    _sec_configure_ufw
    _sec_configure_fail2ban
}
