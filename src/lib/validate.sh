# shellcheck shell=bash
# Input validation & normalization helpers

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( port >= 1 && port <= 65535 )) || return 1
    return 0
}

validate_ufw_port_spec() {
    local spec="$1"
    # Accept formats: 80, 443/tcp, 51820/udp, 8000:8100/tcp
    if [[ "$spec" =~ ^([0-9]+)(/(tcp|udp))?$ ]]; then
        validate_port "${BASH_REMATCH[1]}"
        return $?
    elif [[ "$spec" =~ ^([0-9]+):([0-9]+)/(tcp|udp)$ ]]; then
        local p1="${BASH_REMATCH[1]}"
        local p2="${BASH_REMATCH[2]}"
        validate_port "$p1" && validate_port "$p2" && (( p1 < p2 ))
        return $?
    fi
    return 1
}

validate_ufw_ports_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -z "$item" ]] && continue
        validate_ufw_port_spec "$item" || return 1
    done
    return 0
}

validate_username() {
    local user="$1"
    [[ -n "$user" ]] || return 1
    [[ "$user" != "root" ]] || return 1
    # Standard Linux username: starts with lowercase letter or underscore, max 32 chars
    [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || return 1
    return 0
}

validate_hostname() {
    local hn="$1"
    [[ -n "$hn" ]] || return 1
    (( ${#hn} <= 63 )) || return 1
    [[ "$hn" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || return 1
    return 0
}

validate_timezone() {
    local tz="$1"
    [[ -n "$tz" ]] || return 1
    [[ "/$tz/" != *"/../"* && "/$tz/" != *"/./"* ]] || return 1
    [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]] || return 1
    if [[ -d /usr/share/zoneinfo ]]; then
        [[ -f "/usr/share/zoneinfo/${tz}" ]] || return 1
    fi
    return 0
}

# Only plain OpenSSH keys can serve as login credentials here. In particular,
# a forced command in authorized_keys need not permit an interactive login.
validate_ssh_pubkey_line() {
    local line="$1"
    [[ "$line" != *$'\n'* && "$line" != *$'\r'* ]] || return 1
    [[ "$line" =~ ^[[:space:]]*(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+([A-Za-z0-9+/]+={0,2})([[:space:]].*)?$ ]] || return 1
    ssh-keygen -l -f - <<< "${BASH_REMATCH[1]} ${BASH_REMATCH[3]}" >/dev/null 2>&1
}

# Both wizards and the CLI validate the same selections. Only normalized
# plain keys reach installation and the later authorized_keys check.
validate_ssh_options() {
    local keys line
    SSH_OPTION_ERROR=""
    if [[ -n "$OPT_SSH_KEYS" ]]; then
        command -v ssh-keygen >/dev/null 2>&1 || die "Public key verification needs ssh-keygen. Install openssh-client and retry."
        keys="$(printf '%s\n' "$OPT_SSH_KEYS" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^#/d' -e '/^$/d')"
        if [[ -z "$keys" ]]; then
            SSH_OPTION_ERROR="No public key found in --ssh-key."
            return 1
        fi
        while IFS= read -r line; do
            if ! validate_ssh_pubkey_line "$line"; then
                SSH_OPTION_ERROR="Invalid SSH public key. Supply a plain OpenSSH public key."
                return 1
            fi
        done <<< "$keys"
        OPT_SSH_KEYS="$keys"
    fi
    if [[ "$OPT_DISABLE_ROOT_SSH" == 1 && "$OPT_INSTALL_ROOT_KEY" == 1 ]]; then
        SSH_OPTION_ERROR="Cannot install a root key and disable root SSH together."
    elif [[ "$OPT_DISABLE_ROOT_SSH" == 1 && -z "$OPT_CREATE_USER" ]]; then
        SSH_OPTION_ERROR="Disabling root SSH requires a non-root sudo user (--user)."
    elif [[ -z "$OPT_SSH_KEYS" && ( "$OPT_DISABLE_ROOT_SSH" == 1 || "$OPT_DISABLE_PASSWORD_AUTH" == 1 || "$OPT_INSTALL_ROOT_KEY" == 1 ) ]]; then
        SSH_OPTION_ERROR="Changing SSH authentication or installing a root key requires an explicit --ssh-key."
    elif [[ -n "$OPT_SSH_KEYS" && -z "$OPT_CREATE_USER" && "$OPT_INSTALL_ROOT_KEY" != 1 ]]; then
        SSH_OPTION_ERROR="Choose a non-root user (--user) or explicitly install the key for root (--install-root-key)."
    fi
    [[ -z "$SSH_OPTION_ERROR" ]]
}

# Normalize swap spec: auto | off | <MB> | <N>M | <N>G  -> prints auto | off | <MB>
normalize_swap_spec() {
    local raw
    raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | xargs)"
    case "$raw" in
        auto|"")
            printf 'auto\n'
            return 0
            ;;
        off|none|0)
            printf 'off\n'
            return 0
            ;;
    esac
    if [[ "$raw" =~ ^([1-9][0-9]{0,4})[mM]?$ ]]; then
        local mb="${BASH_REMATCH[1]}"
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    elif [[ "$raw" =~ ^([1-9][0-9]?)[gG]$ ]]; then
        local gb="${BASH_REMATCH[1]}"
        local mb=$(( gb * 1024 ))
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    fi
    return 1
}

validate_ipv4() {
    local ip="$1"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octets=()
        IFS='.' read -r -a octets <<< "$ip"
        local o
        for o in "${octets[@]}"; do
            [[ "$o" == 0 || "$o" != 0* ]] || return 1
            (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    return 1
}

validate_ip_address() {
    local ip="$1" part compressed=0
    local groups=()
    if [[ "$ip" != *:* ]]; then
        validate_ipv4 "$ip"
        return $?
    fi
    if [[ "$ip" == *.* ]]; then
        validate_ipv4 "${ip##*:}" || return 1
        ip="${ip%:*}:0:0"
    fi
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" != *:::* ]] || return 1
    [[ "$ip" != :* || "$ip" == ::* ]] || return 1
    [[ "$ip" != *: || "$ip" == *:: ]] || return 1
    if [[ "$ip" == *::* ]]; then
        [[ "${ip#*::}" != *::* ]] || return 1
        compressed=1
        ip="${ip/::/:}"
        ip="${ip#:}"
        ip="${ip%:}"
    fi
    [[ -n "$ip" ]] || return 0
    IFS=: read -r -a groups <<< "$ip"
    for part in "${groups[@]}"; do
        [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
    (( (compressed && ${#groups[@]} < 8) || (!compressed && ${#groups[@]} == 8) ))
}

validate_dns_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    [[ "$raw" != *, && "$raw" != *$'\n'* ]] || return 1
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -n "$item" ]] || return 1
        validate_ip_address "$item" || return 1
    done
    return 0
}
