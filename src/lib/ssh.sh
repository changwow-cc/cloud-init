# shellcheck shell=bash
# Stage SSH port migrations. No service is restarted until the candidate
# configuration has passed both syntax and effective-policy checks.
SSH_MAIN=/etc/ssh/sshd_config
SSH_DROPIN=/etc/ssh/sshd_config.d/00-vps-init.conf
SSH_SOCKET_FILE=/etc/systemd/system/ssh.socket.d/zz-vps-init.conf
SSHD_BIN=""
SSH_BEFORE=""
SSH_OLD_PORTS=""
SSH_PORTS=""
SSH_PORT_EXPLICIT=0
SSH_SOCKET=0
SSH_PORT_CHANGE=0
SSH_RELOAD_ATTEMPTED=0

_ssh_value() {
    awk -v field="$2" '$1 == field { $1=""; sub(/^ /, ""); print; exit }' <<< "$1"
}

_ssh_ports() {
    awk '$1 == "port" && !seen[$2]++ { print $2 }' <<< "$1" | paste -sd ' ' -
}

_ssh_socket_ports() {
    # systemd reports one or more "address:port (Stream)" pairs.
    systemctl show --property=Listen --value ssh.socket | awk '
        { for (i=2; i<=NF; i++) if ($i=="(Stream)") {
            p=$(i-1); sub(/^.*:/, "", p)
            if (p ~ /^[0-9]+$/ && !seen[p]++) print p
        }}' | paste -sd ' ' -
}

_ssh_listening() {
    local port="$1" listeners
    listeners="$(ss -H -lntp "sport = :$port")" || return 2
    [[ "$listeners" == *'"sshd"'* ]] && return 0
    [[ "$SSH_SOCKET" == 1 && "$listeners" == *'"systemd",pid=1,'* && " $(_ssh_socket_ports) " == *" $port "* ]]
}

_ssh_wait_for_port() {
    local port="$1" state="$2" current
    for _ in 1 2 3 4 5; do
        current=closed
        if _ssh_listening "$port"; then
            current=listening
        elif [[ $? != 1 ]]; then
            log_error "Cannot inspect TCP listeners on $port."
            return 1
        fi
        if [[ "$current" == "$state" ]]; then return 0; fi
        sleep 1
    done
    log_error "Expected SSH port $port to be $state."
    return 1
}

_ssh_plan_ports() {
    local port
    SSH_PORTS="$OPT_SSH_PORT"
    SSH_PORT_CHANGE=0
    for port in $SSH_OLD_PORTS; do
        validate_port "$port" || die "Invalid current SSH port: $port"
        if [[ "$port" != "$OPT_SSH_PORT" ]]; then
            if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
                SSH_PORT_CHANGE=1
            else
                SSH_PORTS+=" $port"
            fi
        fi
    done
    if [[ " $SSH_OLD_PORTS " != *" $OPT_SSH_PORT "* ]]; then
        [[ "$OPT_FINALIZE_SSH_PORT" != 1 ]] || die "First add and test the new SSH port without --finalize-ssh-port."
        SSH_PORT_CHANGE=1
    fi
}

_ssh_tightening_auth() {
    [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 || "$OPT_DISABLE_ROOT_SSH" == 1 ]]
}

# Require the real connection tuple before retiring any login path. A local
# console or sudo without SSH_CONNECTION can still stage a second listener.
_ssh_check_session() {
    local client client_port server server_port extra
    if [[ -z "${SSH_CONNECTION:-}" ]]; then
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]] || _ssh_tightening_auth; then
            local msg="Run from an SSH session on port $OPT_SSH_PORT. With sudo use sudo --preserve-env=SSH_CONNECTION bash init.sh ..."
            if is_dry_run; then
                log_warn "SSH_CONNECTION missing. Real execution will stop. $msg"
            else
                die "SSH_CONNECTION missing. $msg"
            fi
        fi
        return 0
    fi
    read -r client client_port server server_port extra <<< "$SSH_CONNECTION"
    if [[ -n "$extra" || "$SSH_CONNECTION" == *$'\n'* ]] ||
       ! validate_ip_address "$client" || ! validate_ip_address "$server" ||
       ! validate_port "$client_port" || ! validate_port "$server_port"; then
        die "Malformed SSH_CONNECTION. Reconnect before changing SSH."
    fi
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]] || _ssh_tightening_auth; then
        [[ "$server_port" == "$OPT_SSH_PORT" ]] || die "Reconnect on port $OPT_SSH_PORT before retiring old access."
    fi
}

# Without PAM, a locked Linux account can be rejected before public-key
# authentication. Inspect only the status, never modify the account password.
_ssh_check_account() {
    local config="$1" user="${OPT_CREATE_USER:-root}" status
    [[ "$(_ssh_value "$config" usepam)" == no ]] || return 0
    status="$(LC_ALL=C passwd -S "$user" 2>/dev/null)" || status=""
    case "$status" in
        "$user P "*|"$user NP "*) return 0 ;;
    esac
    if _ssh_tightening_auth; then
        die "UsePAM no: '$user' is locked or its status is unknown. Refusing to disable existing login methods."
    fi
    log_warn "UsePAM no: '$user' may be locked. Verify key login before closing the current session."
}

_ssh_prepare() {
    SSH_SOCKET=0
    SSH_RELOAD_ATTEMPTED=0
    if is_dry_run; then
        SSH_OLD_PORTS="$(detect_current_ssh_port)"
        SSH_BEFORE=""
        if [[ -f "$SSH_MAIN" && "$EUID" == 0 ]] && command -v sshd >/dev/null; then
            SSH_BEFORE="$(sshd -T 2>/dev/null || true)"
            if [[ -n "$SSH_BEFORE" ]]; then SSH_OLD_PORTS="$(_ssh_ports "$SSH_BEFORE")"; fi
        fi
    else
        SSHD_BIN="$(command -v sshd || true)"
        [[ -x "$SSHD_BIN" && -f "$SSH_MAIN" ]] || die "OpenSSH server is required for the security module."
        mkdir -p /run/sshd
        "$SSHD_BIN" -t || die "Current sshd config is invalid. No SSH or firewall changes made."
        SSH_BEFORE="$("$SSHD_BIN" -T)"
        SSH_OLD_PORTS="$(_ssh_ports "$SSH_BEFORE")"
        if ! command -v ss >/dev/null 2>&1; then apt_install iproute2; fi
    fi
    if has_systemd && systemctl is-active --quiet ssh.socket; then
        SSH_SOCKET=1
        SSH_OLD_PORTS="$(_ssh_socket_ports)"
    fi
    [[ -n "$SSH_OLD_PORTS" ]] || die "Could not determine active SSH ports."
    if [[ "$SSH_PORT_EXPLICIT" == 0 ]]; then
        OPT_SSH_PORT="${SSH_OLD_PORTS%% *}"
    fi
    _ssh_plan_ports
    if [[ "$SSH_PORT_CHANGE" == 1 && "$SSH_SOCKET" == 1 ]]; then
        # Never turn an address-specific socket into a wildcard listener.
        if ! systemctl show --property=Listen --value ssh.socket | awk '
            { for (i=2; i<=NF; i++) if ($i=="(Stream)" && $(i-1) !~ /^((\[::\]|0\.0\.0\.0|\*):)?[0-9]+$/) exit 1 }'; then
            die "Custom ssh.socket listen addresses detected. Change these manually."
        fi
    fi
    if ! is_dry_run; then
        local listeners session_port
        _ssh_check_session
        if [[ -n "${SSH_CONNECTION:-}" ]]; then
            read -r _ _ _ session_port <<< "$SSH_CONNECTION"
            [[ " $SSH_OLD_PORTS " == *" $session_port "* ]] \
                || die "Current session uses a port outside the detected SSH config. Check service overrides first."
        elif [[ "$SSH_PORT_CHANGE" == 1 ]]; then
            log_warn "SSH_CONNECTION missing. Cannot compare this session with the detected listeners."
        fi
        if _ssh_tightening_auth || [[ -n "$OPT_SSH_KEYS" ]]; then
            _ssh_check_account "$SSH_BEFORE"
        fi
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
            _ssh_listening "$OPT_SSH_PORT" || die "Tested SSH port is not listening."
        elif [[ "$SSH_PORT_CHANGE" == 1 ]]; then
            listeners="$(ss -H -lnt "sport = :$OPT_SSH_PORT")"
            [[ -z "$listeners" ]] || die "Port $OPT_SSH_PORT is already in use."
        fi
    fi
    if [[ "$SSH_PORTS" == *" "* ]]; then
        log_warn "Keeping SSH ports $SSH_PORTS. Test $OPT_SSH_PORT before using --finalize-ssh-port."
    fi
}

_ssh_enable_include() {
    # Avoid activating unrelated snippets on systems without the default Include.
    if grep -Fqx "Include $SSH_DROPIN" "$SSH_MAIN" || grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/(\*|00-vps-init)\.conf([[:space:]]|$)' "$SSH_MAIN"; then
        return 0
    fi
    local tmp
    tmp="$(mktemp "${SSH_MAIN}.tmp.XXXXXXXX")"
    cp -p "$SSH_MAIN" "$tmp"
    { printf 'Include %s\n' "$SSH_DROPIN"; cat "$SSH_MAIN"; } > "$tmp"
    mv "$tmp" "$SSH_MAIN"
}

_ssh_render_config() {
    local port kbd=KbdInteractiveAuthentication
    if [[ "$SSH_BEFORE" == *challengeresponseauthentication* && "$SSH_BEFORE" != *kbdinteractiveauthentication* ]]; then
        kbd=ChallengeResponseAuthentication
    fi
    printf '# Managed by vps-init (%s)\n' "$VPS_INIT_VERSION"
    for port in $SSH_PORTS; do printf 'Port %s\n' "$port"; done
    # Preserve earlier managed decisions, including on a plain second run.
    # Unmanaged options stay with the administrator or distribution defaults.
    if [[ -f "$SSH_DROPIN" ]]; then
        awk -v pw="$OPT_DISABLE_PASSWORD_AUTH" -v root="$OPT_DISABLE_ROOT_SSH" '
            tolower($1)=="pubkeyauthentication" ||
            (!pw && tolower($1) ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)$/) ||
            (!root && tolower($1)=="permitrootlogin") { print }
        ' "$SSH_DROPIN"
    fi
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then
        printf 'PasswordAuthentication no\n%s no\n' "$kbd"
    fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then
        printf 'PermitRootLogin no\n'
    fi
    printf '%s\n' 'MaxAuthTries 4' 'ClientAliveInterval 300' 'ClientAliveCountMax 2' 'X11Forwarding no'
}

_ssh_verify_policy() {
    local after="$1" field expected port ports
    ports="$(_ssh_ports "$after")"
    for port in $SSH_PORTS; do
        [[ " $ports " == *" $port "* ]] || die "sshd ignored requested Port $port."
    done
    if [[ "$OPT_FINALIZE_SSH_PORT" == 1 && "$ports" != "$OPT_SSH_PORT" ]]; then
        die "Another SSH config still sets Port ($ports). Review it before retiring old listeners."
    fi
    for field in passwordauthentication kbdinteractiveauthentication challengeresponseauthentication permitrootlogin pubkeyauthentication; do
        expected="$(_ssh_value "$SSH_BEFORE" "$field")"
        [[ -n "$expected" ]] || continue
        case "$field" in
            passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)
                if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then expected=no; fi ;;
            permitrootlogin)
                if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then expected=no; fi ;;
        esac
        [[ "$(_ssh_value "$after" "$field")" == "$expected" ]] || die "Unexpected effective SSH setting: $field. Check Include order."
    done
}

_ssh_verify_key_login() {
    local user="${OPT_CREATE_USER:-root}" addr laddr cfg paths home methods
    _ssh_check_session
    _sec_user_has_valid_key "$user" || die "No verified supplied key in $user's authorized_keys."
    read -r addr _ laddr _ <<< "$SSH_CONNECTION"
    cfg="$("$SSHD_BIN" -T -C "user=$user,host=$addr,addr=$addr,laddr=$laddr,lport=$OPT_SSH_PORT")"
    _ssh_check_account "$cfg"
    [[ "$(_ssh_value "$cfg" pubkeyauthentication)" == yes ]] || die "Public key login is disabled for $user."
    methods="$(_ssh_value "$cfg" authenticationmethods)"
    [[ "$methods" == any || " $methods " == *" publickey "* ]] || die "Additional authentication is required for $user."
    paths=" $(_ssh_value "$cfg" authorizedkeysfile) "
    home="$(_sec_get_home_dir "$user")"
    [[ "$paths" == *" .ssh/authorized_keys "* || "$paths" == *" %h/.ssh/authorized_keys "* || "$paths" == *" $home/.ssh/authorized_keys "* ]] \
        || die "sshd does not read the installed authorized_keys for $user."
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then
        [[ "$(_ssh_value "$cfg" passwordauthentication)" == no ]] || die "A Match block overrides password policy."
        if grep -Eq '^(kbdinteractiveauthentication|challengeresponseauthentication) yes$' <<< "$cfg"; then
            die "A Match block overrides keyboard-interactive policy."
        fi
    fi
    if [[ "$user" == root ]]; then
        case "$(_ssh_value "$cfg" permitrootlogin)" in
            yes|without-password|prohibit-password) ;;
            *) die "Root cannot log in with this key. Use a non-root user instead." ;;
        esac
    elif [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then
        local true_bin
        true_bin="$(type -P true)" || die "Missing true executable for sudo verification."
        sudo -n -u "$user" -- /usr/bin/sudo -n "$true_bin" || die "Passwordless sudo check failed for $user."
        local root_cfg
        root_cfg="$("$SSHD_BIN" -T -C "user=root,host=$addr,addr=$addr,laddr=$laddr,lport=$OPT_SSH_PORT")"
        [[ "$(_ssh_value "$root_cfg" permitrootlogin)" == no ]] || die "A Match block overrides root login policy."
    fi
    if grep -Eq '^(allowusers|denyusers|allowgroups|denygroups) ' <<< "$cfg" || [[ "$(_ssh_value "$cfg" forcecommand)" != none ]]; then
        die "Custom SSH access restrictions require manual review before disabling login methods."
    fi
}

_ssh_reload() {
    if has_systemd; then
        if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
            systemctl daemon-reload && systemctl restart ssh.socket ssh.service
        else
            systemctl reload-or-restart ssh.service
        fi
    else
        service ssh reload || service ssh restart
    fi
}

_ssh_recover() {
    local failed=0 port
    if [[ "$SSH_RELOAD_ATTEMPTED" == 1 ]]; then
        "$SSHD_BIN" -t && _ssh_reload || failed=1
        for port in $SSH_OLD_PORTS; do
            _ssh_wait_for_port "$port" listening || failed=1
        done
    fi
    if [[ "$OPT_ENABLE_UFW" == 1 && "$UFW_CHANGED" == 1 ]]; then
        if [[ "$UFW_WAS_ACTIVE" == 1 ]]; then
            ufw reload || failed=1
        elif [[ "$UFW_ENABLE_ATTEMPTED" == 1 ]]; then
            ufw --force disable || failed=1
        fi
    fi
    return "$failed"
}

_ssh_apply() {
    local content port socket_cfg after
    content="$(_ssh_render_config)"
    if ! is_dry_run; then _ssh_enable_include; fi
    write_managed_file "$SSH_DROPIN" 0644 "$content"
    if [[ "$SSH_SOCKET" == 1 && "$SSH_PORT_CHANGE" == 1 ]]; then
        socket_cfg=$'[Socket]\nListenStream='
        for port in $SSH_PORTS; do socket_cfg+=$'\n'"ListenStream=$port"; done
        write_managed_file "$SSH_SOCKET_FILE" 0644 "$socket_cfg"
    fi
    if is_dry_run; then
        log_info "[dry-run] Validate sshd -t / -T, reload SSH and verify listeners: $SSH_PORTS"
    else
        "$SSHD_BIN" -t || die "sshd configuration test failed."
        after="$("$SSHD_BIN" -T)"
        _ssh_verify_policy "$after"
        if _ssh_tightening_auth; then
            _ssh_verify_key_login
        fi
        SSH_RELOAD_ATTEMPTED=1
        _ssh_reload || die "SSH reload failed."
        for port in $SSH_PORTS; do
            _ssh_wait_for_port "$port" listening
        done
        if [[ "$OPT_FINALIZE_SSH_PORT" == 1 ]]; then
            for port in $SSH_OLD_PORTS; do
                if [[ "$port" != "$OPT_SSH_PORT" ]]; then
                    _ssh_wait_for_port "$port" closed
                fi
            done
        fi
    fi
    local pw=unchanged root=unchanged
    if [[ "$OPT_DISABLE_PASSWORD_AUTH" == 1 ]]; then pw=no; fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 ]]; then root=no; fi
    add_summary "SSH      : Port $SSH_PORTS | PasswordAuth=$pw | PermitRootLogin=$root"
}
