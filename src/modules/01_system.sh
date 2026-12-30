# shellcheck shell=bash
# Module 01: System base (APT upgrade, UTC timezone, hostname, automatic Swap)

_system_apt_upgrade() {
    if [[ "${OPT_APT_UPGRADE:-1}" -ne 1 ]]; then
        log_info "Skipping APT upgrade (--no-apt-upgrade)."
        return 0
    fi
    apt_update_once
    log_info "Upgrading installed packages (non-interactive)..."
    if is_dry_run; then
        log_info "[dry-run] apt-get upgrade -y"
        return 0
    fi
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold"
    log_ok "System packages upgraded."
}

_system_set_timezone() {
    local tz="${OPT_TIMEZONE:-UTC}"
    validate_timezone "$tz" || die "Invalid timezone: ${tz}"

    local current_tz=""
    if command -v timedatectl >/dev/null 2>&1 && has_systemd; then
        current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    elif [[ -f /etc/timezone ]]; then
        current_tz="$(tr -d '[:space:]' < /etc/timezone)"
    fi

    if [[ "$current_tz" == "$tz" ]]; then
        log_info "Timezone already set to ${tz}."
        add_summary "Timezone : ${tz} (unchanged)"
        return 0
    fi

    log_info "Setting timezone to ${tz}..."
    if is_dry_run; then
        log_info "[dry-run] Set timezone to ${tz}"
        add_summary "Timezone : ${tz} (dry-run)"
        return 0
    fi

    if command -v timedatectl >/dev/null 2>&1 && has_systemd; then
        timedatectl set-timezone "$tz"
    else
        ln -snf "/usr/share/zoneinfo/${tz}" /etc/localtime
        printf '%s\n' "$tz" > /etc/timezone
    fi
    log_ok "Timezone set to ${tz}."
    add_summary "Timezone : ${tz}"
}

_system_set_hostname() {
    local target_hn="${OPT_HOSTNAME:-}"
    if [[ -z "$target_hn" ]]; then
        local cur_hn
        cur_hn="$(hostname 2>/dev/null || printf 'unknown')"
        log_info "Keeping current hostname (${cur_hn})."
        return 0
    fi

    validate_hostname "$target_hn" || die "Invalid hostname: ${target_hn}"

    local current_hn
    current_hn="$(hostname 2>/dev/null || true)"
    if [[ "$current_hn" != "$target_hn" ]]; then
        log_info "Setting hostname to ${target_hn}..."
        if is_dry_run; then
            log_info "[dry-run] hostnamectl set-hostname ${target_hn}"
        elif command -v hostnamectl >/dev/null 2>&1 && has_systemd; then
            hostnamectl set-hostname "$target_hn"
        else
            backup_file /etc/hostname
            printf '%s\n' "$target_hn" > /etc/hostname
            hostname "$target_hn"
        fi
        log_ok "Hostname set to ${target_hn}."
    else
        log_info "Hostname already set to ${target_hn}."
    fi

    # Keep /etc/hosts in sync to avoid `sudo: unable to resolve host`
    if is_dry_run; then
        log_info "[dry-run] Ensure '127.0.1.1 ${target_hn}' in /etc/hosts"
    else
        if [[ ! -f /etc/hosts ]]; then
            printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$target_hn" > /etc/hosts
        elif grep -Eq '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
            if ! grep -Eq "^127\.0\.1\.1[[:space:]]+${target_hn}([[:space:]]|\$)" /etc/hosts; then
                backup_file /etc/hosts
                sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 ${target_hn}/" /etc/hosts
                log_ok "Updated 127.0.1.1 entry in /etc/hosts."
            fi
        else
            backup_file /etc/hosts
            printf '127.0.1.1 %s\n' "$target_hn" >> /etc/hosts
            log_ok "Added 127.0.1.1 ${target_hn} to /etc/hosts."
        fi
    fi
    add_summary "Hostname : ${target_hn}"
}

_system_calc_auto_swap_mb() {
    local ram_kb ram_mb target_mb avail_mb max_safe_mb
    ram_kb="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || echo 1048576)"
    ram_mb=$(( ram_kb / 1024 ))

    if (( ram_mb <= 2048 )); then
        target_mb=2048
    elif (( ram_mb <= 4096 )); then
        target_mb=4096
    else
        target_mb=2048
    fi

    # Safety cap: never consume more than 25% of free space on /
    avail_mb="$(df -Pm / 2>/dev/null | awk 'NR==2 { print $4 }')"
    if [[ "$avail_mb" =~ ^[0-9]+$ ]]; then
        max_safe_mb=$(( avail_mb / 4 ))
        if (( max_safe_mb < 512 )); then
            printf '0\n'
            return 0
        fi
        if (( target_mb > max_safe_mb )); then
            target_mb="$max_safe_mb"
        fi
    fi

    printf '%s\n' "$target_mb"
}

_system_create_swapfile() {
    local fstype="$1" size_mb="$2" file="$3"
    # btrfs-progs creates a preallocated NOCOW file and formats it as swap.
    if [[ "$fstype" == btrfs ]]; then
        if ! command -v btrfs >/dev/null || ! btrfs filesystem mkswapfile --size "${size_mb}M" "$file"; then
            log_warn "Btrfs swap requires a supported filesystem and 'btrfs filesystem mkswapfile'."
            return 1
        fi
        return 0
    fi
    if ! command -v fallocate >/dev/null || ! fallocate -l "${size_mb}M" "$file" 2>/dev/null; then
        dd if=/dev/zero of="$file" bs=1M count="$size_mb" status=none || return 1
    fi
    chmod 0600 "$file" && mkswap "$file" >/dev/null
}

_system_setup_swap() {
    local mode="${OPT_SWAP_MODE:-auto}"
    if [[ "$mode" == "off" ]]; then
        log_info "Swap setup disabled (--swap off)."
        add_summary "Swap     : skipped (off)"
        return 0
    fi

    # Idempotency: if swap is already active (partition, zram, or swapfile), keep it
    if swapon --show --noheadings 2>/dev/null | grep -q .; then
        local existing
        existing="$(swapon --show --noheadings --bytes 2>/dev/null | awk '{sum+=$3} END {printf "%dMB", sum/1048576}')"
        log_info "Swap already active (${existing}); skipping creation."
        add_summary "Swap     : already active (${existing})"
        return 0
    fi

    if [[ -L /swapfile || ( -e /swapfile && ! -f /swapfile ) ]]; then
        log_warn "Refusing to touch a non-regular /swapfile."
        return 0
    fi
    if [[ -f /swapfile ]]; then
        log_info "/swapfile already exists; activating if needed."
        if ! is_dry_run; then
            chmod 0600 /swapfile
            if ! swapon /swapfile; then
                log_warn "Existing /swapfile could not be activated. Preserved it unchanged."
                add_summary "Swap     : existing file inactive"
                return 0
            fi
        fi
        add_summary "Swap     : existing /swapfile"
        return 0
    fi

    local size_mb
    if [[ "$mode" == "auto" ]]; then
        size_mb="$(_system_calc_auto_swap_mb)"
        if (( size_mb <= 0 )); then
            log_warn "Insufficient free disk space on / for swapfile; skipping."
            add_summary "Swap     : skipped (low disk space)"
            return 0
        fi
    else
        size_mb="$mode"
    fi

    log_info "Creating ${size_mb}MB swapfile at /swapfile..."
    if is_dry_run; then
        log_info "[dry-run] Create ${size_mb}MB /swapfile, mkswap, swapon, add to /etc/fstab"
        add_summary "Swap     : ${size_mb}MB /swapfile (dry-run)"
        return 0
    fi

    local fstype
    fstype="$(stat -f -c %T / 2>/dev/null || echo unknown)"
    if ! _system_create_swapfile "$fstype" "$size_mb" /swapfile; then
        rm -f /swapfile
        log_warn "Unable to create a usable swapfile. Skipping swap."
        add_summary "Swap     : unsupported in this environment"
        return 0
    fi

    chmod 0600 /swapfile
    if ! swapon /swapfile 2>/dev/null; then
        rm -f /swapfile
        log_warn "swapon failed (container/VZ kernel may forbid swap); removed /swapfile."
        add_summary "Swap     : unsupported in this environment"
        return 0
    fi

    if ! grep -Eq '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        backup_file /etc/fstab
        printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
    fi

    log_ok "Enabled ${size_mb}MB swapfile at /swapfile."
    add_summary "Swap     : ${size_mb}MB /swapfile"
}

run_module_system() {
    log_step "Module 1/5: System Base"
    _system_apt_upgrade
    _system_set_timezone
    _system_set_hostname
    _system_setup_swap
}
