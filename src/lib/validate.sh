# shellcheck shell=bash
# Input validation & normalization helpers

validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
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
    [[ "$tz" =~ ^[A-Za-z0-9._+-]+(/[A-Za-z0-9._+-]+)*$ ]] || return 1
    if [[ -d /usr/share/zoneinfo ]]; then
        [[ -f "/usr/share/zoneinfo/${tz}" ]] || return 1
    fi
    return 0
}

# Validate a single SSH public key line (supports optional key options prefix)
validate_ssh_pubkey_line() {
    local line="$1"
    # Trim leading/trailing spaces
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" || "$line" == \#* ]] && return 1

    # Match standard OpenSSH public key type + base64 blob
    if [[ "$line" =~ (^|[[:space:]])(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/]{16,}={0,3}([[:space:]].*)?$ ]]; then
        return 0
    fi
    return 1
}

# Normalize swap spec: auto | off | <MB> | <N>M | <N>G  -> prints auto | off | <MB>
normalize_swap_spec() {
    local raw="${1,,}"
    raw="$(printf '%s' "$raw" | xargs)"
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
    if [[ "$raw" =~ ^([0-9]+)[mM]?$ ]]; then
        local mb="${BASH_REMATCH[1]}"
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    elif [[ "$raw" =~ ^([0-9]+)[gG]$ ]]; then
        local gb="${BASH_REMATCH[1]}"
        local mb=$(( gb * 1024 ))
        (( mb >= 128 && mb <= 65536 )) || return 1
        printf '%s\n' "$mb"
        return 0
    fi
    return 1
}

validate_ip_address() {
    local ip="$1"
    # IPv4 check
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octets=()
        IFS='.' read -r -a octets <<< "$ip"
        local o
        for o in "${octets[@]}"; do
            (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
        done
        return 0
    fi
    # Basic IPv6 check (contains at least two colons and valid hex/colon chars)
    if [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:*:* ]]; then
        return 0
    fi
    return 1
}

validate_dns_list() {
    local raw="$1"
    [[ -z "$raw" ]] && return 0
    local items=()
    IFS=',' read -r -a items <<< "$raw"
    local item
    for item in "${items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -z "$item" ]] && continue
        validate_ip_address "$item" || return 1
    done
    return 0
}
