# shellcheck shell=bash
# Core utilities: logging, color output, OS detection, backup, idempotent file helpers

# --- Colors (disabled automatically when not a tty) ---
if [[ -t 1 || -t 2 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_CYAN=$'\033[36m'
else
    C_RESET=""
    C_BOLD=""
    C_RED=""
    C_GREEN=""
    C_YELLOW=""
    C_BLUE=""
    C_CYAN=""
fi

# --- Global runtime state ---
VPS_INIT_VERSION="${VPS_INIT_VERSION:-dev}"
VPS_INIT_START_TS="${VPS_INIT_START_TS:-$(date -u +%Y%m%d-%H%M%S)}"
VPS_INIT_BACKUP_DIR=""
VPS_INIT_WARNINGS=()
VPS_INIT_SUMMARY=()
OS_ID=""
OS_VERSION_ID=""
OS_CODENAME=""
OS_PRETTY_NAME=""
APT_UPDATED=0

# --- Logging ---
_write_log_file() {
    local msg="$1"
    if [[ -n "${VPS_INIT_LOG_FILE:-}" && "${VPS_INIT_DRY_RUN:-0}" -eq 0 ]]; then
        local log_dir
        log_dir="$(dirname "$VPS_INIT_LOG_FILE")"
        if [[ -d "$log_dir" && -w "$log_dir" ]] || [[ -w "$VPS_INIT_LOG_FILE" ]]; then
            printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$msg" >> "$VPS_INIT_LOG_FILE" 2>/dev/null || true
        fi
    fi
}

log_info() {
    printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"
    _write_log_file "[INFO] $*"
}

log_ok() {
    printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"
    _write_log_file "[OK] $*"
}

log_warn() {
    printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
    _write_log_file "[WARN] $*"
    VPS_INIT_WARNINGS+=("$*")
}

log_error() {
    printf '%s[ERR ]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
    _write_log_file "[ERR] $*"
}

log_step() {
    printf '\n%s%s==> %s%s\n' "$C_BOLD" "$C_CYAN" "$*" "$C_RESET"
    _write_log_file "==> $*"
}

add_summary() {
    VPS_INIT_SUMMARY+=("$*")
}

die() {
    log_error "$*"
    exit 1
}

# --- Execution helpers (dry-run aware) ---
is_dry_run() {
    [[ "${VPS_INIT_DRY_RUN:-0}" -eq 1 ]]
}

run_cmd() {
    if is_dry_run; then
        log_info "[dry-run] $*"
        return 0
    fi
    "$@"
}

# --- Privilege & OS checks ---
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        if is_dry_run; then
            log_warn "Not running as root (allowed only in --dry-run mode)."
            return 0
        fi
        die "This script must be run as root (e.g. curl -fsSL <url> | sudo bash)."
    fi
}

detect_os() {
    if [[ ! -r /etc/os-release ]]; then
        die "Cannot detect operating system: /etc/os-release not found."
    fi
    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-unknown}"
    OS_CODENAME="${VERSION_CODENAME:-}"
    OS_PRETTY_NAME="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"

    case "$OS_ID" in
        debian|ubuntu)
            ;;
        *)
            if [[ "${ID_LIKE:-}" == *debian* ]]; then
                log_warn "Detected Debian-like OS (${OS_PRETTY_NAME}); proceeding with APT mode."
            else
                die "Unsupported OS: ${OS_PRETTY_NAME}. This script supports Debian and Ubuntu."
            fi
            ;;
    esac

    if ! command -v apt-get >/dev/null 2>&1; then
        die "apt-get not found. This script requires an APT-based Debian/Ubuntu system."
    fi
}

has_systemd() {
    [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1
}

# --- APT helpers ---
apt_update_once() {
    if [[ "$APT_UPDATED" -eq 1 ]]; then
        return 0
    fi
    log_info "Updating APT package index..."
    if is_dry_run; then
        log_info "[dry-run] apt-get update -qq"
        APT_UPDATED=1
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
}

apt_install() {
    local pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0
    apt_update_once
    log_info "Installing packages: ${pkgs[*]}"
    if is_dry_run; then
        log_info "[dry-run] apt-get install -y --no-install-recommends ${pkgs[*]}"
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        "${pkgs[@]}"
}

# --- Backup helpers (idempotent per run, preserves directory structure) ---
init_backup_dir() {
    if [[ -n "$VPS_INIT_BACKUP_DIR" ]]; then
        return 0
    fi
    local root="${VPS_INIT_BACKUP_ROOT:-/var/backups/vps-init}"
    if is_dry_run; then
        VPS_INIT_BACKUP_DIR="$root/$VPS_INIT_START_TS"
    else
        (umask 077 && mkdir -p "$root")
        VPS_INIT_BACKUP_DIR="$(mktemp -d "$root/$VPS_INIT_START_TS.XXXXXXXX")"
    fi
}

backup_file() {
    local src="$1"
    [[ -e "$src" ]] || return 0
    init_backup_dir
    local rel="${src#/}"
    local dest="${VPS_INIT_BACKUP_DIR}/${rel}"

    if is_dry_run; then
        log_info "[dry-run] Backup ${src} -> ${dest}"
        return 0
    fi

    # Never overwrite an existing backup within the same run
    if [[ -e "$dest" ]]; then
        return 0
    fi

    mkdir -p "$(dirname "$dest")"
    cp -a "$src" "$dest"
    log_info "Backed up ${src} -> ${dest}"
}

# A failed service reconfiguration must also undo newly created files. Keep
# the on-disk backups for inspection even after a successful rollback.
CHANGE_FILES=()
CHANGE_RECOVER=""

begin_config_change() {
    local recover="$1" file
    shift
    [[ -z "$CHANGE_RECOVER" ]] || die "Nested configuration changes are unsupported."
    init_backup_dir
    CHANGE_FILES=()
    for file in "$@"; do
        [[ "$file" == /* && ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] \
            || die "Refusing to replace non-regular file: $file"
        backup_file "$file"
        CHANGE_FILES+=("$file")
    done
    CHANGE_RECOVER="$recover"
    trap 'rollback_config_change "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
}

commit_config_change() {
    trap - EXIT INT TERM HUP
    CHANGE_RECOVER=""
    CHANGE_FILES=()
}

rollback_config_change() {
    local status="$1" file saved failed=0
    trap - EXIT INT TERM HUP
    set +e
    log_error "Configuration failed. Restoring files from $VPS_INIT_BACKUP_DIR"
    for file in "${CHANGE_FILES[@]}"; do
        saved="${VPS_INIT_BACKUP_DIR}${file}"
        if [[ -f "$saved" ]]; then
            cp -a "$saved" "$file" || failed=1
        else
            rm -f -- "$file" || failed=1
        fi
    done
    "$CHANGE_RECOVER" || failed=1
    if (( failed )); then
        log_error "Rollback incomplete! Keep this session open and check the service and backups."
    fi
    (( status != 0 )) || status=1
    exit "$status"
}

# --- Idempotent file write helpers ---
# Write full file atomically with backup if changed
write_managed_file() {
    local target="$1"
    local mode="$2"
    local content="$3"

    if is_dry_run; then
        log_info "[dry-run] Write managed file ${target} (mode ${mode})"
        return 0
    fi

    local tmp
    mkdir -p "$(dirname "$target")"
    tmp="$(mktemp "${target}.tmp.XXXXXXXX")"
    printf '%s\n' "$content" > "$tmp"

    if [[ -f "$target" ]] && cmp -s "$tmp" "$target"; then
        rm -f "$tmp"
        chmod "$mode" "$target"
        log_info "No change needed for ${target}"
        return 0
    fi

    if [[ -e "$target" ]]; then
        backup_file "$target"
    fi

    chmod "$mode" "$tmp"
    mv "$tmp" "$target"
    log_ok "Updated ${target}"
}

# Idempotently insert or replace a marked block in a config file
# Markers:
#   # >>> vps-init: <block_id> >>>
#   ...
#   # <<< vps-init: <block_id> <<<
ensure_managed_block() {
    local target="$1"
    local block_id="$2"
    local content="$3"
    local owner="${4:-}"
    local prefix="${5:-#}"

    local start_marker="$prefix >>> vps-init: ${block_id} >>>"
    local end_marker="$prefix <<< vps-init: ${block_id} <<<"
    local old_start="# >>> vps-init: ${block_id} >>>"
    local old_end="# <<< vps-init: ${block_id} <<<"

    if is_dry_run; then
        log_info "[dry-run] Ensure managed block '${block_id}' in ${target}"
        return 0
    fi

    mkdir -p "$(dirname "$target")"
    if [[ ! -f "$target" ]]; then
        touch "$target"
    fi

    local tmp_out tmp_block
    tmp_out="$(mktemp)"
    tmp_block="$(mktemp)"
    {
        printf '%s\n' "$start_marker"
        printf '%s\n' "$content"
        printf '%s\n' "$end_marker"
    } > "$tmp_block"

    # Migrate old Vim blocks that used invalid shell-style comments.
    if grep -Fqx "$old_start" "$target" && grep -Fqx "$old_end" "$target"; then
        start_marker="$old_start"
        end_marker="$old_end"
    fi
    if grep -Fqx "$start_marker" "$target" && grep -Fqx "$end_marker" "$target"; then
        awk -v start="$start_marker" -v end="$end_marker" -v block_file="$tmp_block" '
            $0 == start {
                while ((getline line < block_file) > 0) print line
                close(block_file)
                in_block = 1
                next
            }
            $0 == end {
                in_block = 0
                next
            }
            !in_block { print }
        ' "$target" > "$tmp_out"
    else
        cat "$target" > "$tmp_out"
        # Ensure blank line separation if file is non-empty
        if [[ -s "$tmp_out" ]]; then
            printf '\n' >> "$tmp_out"
        fi
        cat "$tmp_block" >> "$tmp_out"
    fi

    rm -f "$tmp_block"

    if cmp -s "$tmp_out" "$target"; then
        rm -f "$tmp_out"
    else
        backup_file "$target"
        mv "$tmp_out" "$target"
        log_ok "Updated managed block '${block_id}' in ${target}"
    fi

    if [[ -n "$owner" ]]; then
        chown "$owner" "$target"
    fi
}

# Detect current active SSH port (for display & default value)
detect_current_ssh_port() {
    local port="" ports
    if has_systemd && systemctl is-active --quiet ssh.socket 2>/dev/null; then
        ports="$(_ssh_socket_ports)" || die "Cannot read the active ssh.socket listeners."
        port="${ports%% *}"
        validate_port "$port" || die "Cannot determine the port of the active ssh.socket."
        printf '%s\n' "$port"
        return 0
    fi
    if [[ -f /etc/ssh/sshd_config ]]; then
        # Check sshd -T if available and running as root
        if command -v sshd >/dev/null 2>&1 && [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
            port="$(sshd -T 2>/dev/null | awk '$1 == "port" && !found++ { print $2 }' || true)"
        fi
        if [[ -z "$port" ]]; then
            port="$(awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2; exit }' /etc/ssh/sshd_config 2>/dev/null || true)"
        fi
    fi
    printf '%s\n' "${port:-22}"
}

# Detect primary public/local IPv4 for final SSH hint
detect_server_ip() {
    local ip=""
    if command -v ip >/dev/null 2>&1; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}' || true)"
    fi
    if [[ -z "$ip" ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    printf '%s\n' "${ip:-<YOUR_VPS_IP>}"
}
