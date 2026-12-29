# shellcheck shell=bash
# Module 03: Network tuning (BBR + fq, conservative TCP sysctl, optional DNS)

_net_configure_sysctl_bbr() {
    if [[ "${OPT_ENABLE_BBR:-1}" -ne 1 ]]; then
        log_info "BBR / sysctl tuning disabled (--no-bbr)."
        add_summary "Network  : sysctl tuning skipped"
        return 0
    fi

    local bbr_available=0
    if is_dry_run; then
        bbr_available=1
    else
        modprobe tcp_bbr 2>/dev/null || true
        if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
            bbr_available=1
        fi
    fi

    local bbr_lines=""
    if [[ "$bbr_available" -eq 1 ]]; then
        bbr_lines="net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr"
    else
        log_warn "Kernel does not report BBR support; applying TCP tuning without BBR."
        bbr_lines="# BBR not supported by current kernel"
    fi

    local sysctl_file="/etc/sysctl.d/99-vps-init.conf"
    local sysctl_content
    sysctl_content="# Managed by vps-init (${VPS_INIT_VERSION})
# Congestion control
${bbr_lines}

# Socket & TCP tuning (conservative VPS defaults)
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1"

    write_managed_file "$sysctl_file" 0644 "$sysctl_content"

    if is_dry_run; then
        log_info "[dry-run] sysctl --system"
        add_summary "Network  : BBR + fq + TCP sysctl (dry-run)"
        return 0
    fi

    if sysctl -p "$sysctl_file" >/dev/null 2>&1; then
        local active_cc
        active_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
        log_ok "Applied sysctl network tuning (congestion control: ${active_cc})."
        add_summary "Network  : congestion=${active_cc}, sysctl applied"
    else
        log_warn "Some sysctl parameters could not be applied (common in restricted containers)."
        add_summary "Network  : sysctl partially applied (restricted kernel)"
    fi
}

_net_configure_dns() {
    local dns_raw="${OPT_DNS_SERVERS:-}"
    [[ -z "$dns_raw" ]] && return 0

    validate_dns_list "$dns_raw" || die "Invalid DNS list: ${dns_raw}"

    local dns_ips=()
    local raw_items=()
    IFS=',' read -r -a raw_items <<< "$dns_raw"
    local item
    for item in "${raw_items[@]}"; do
        item="$(printf '%s' "$item" | xargs)"
        [[ -n "$item" ]] && dns_ips+=("$item")
    done
    [[ ${#dns_ips[@]} -eq 0 ]] && return 0

    if has_systemd && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        log_info "Configuring DNS via systemd-resolved (${dns_ips[*]})..."
        local conf_file="/etc/systemd/resolved.conf.d/99-vps-init.conf"
        local conf_content
        conf_content="# Managed by vps-init (${VPS_INIT_VERSION})
[Resolve]
DNS=${dns_ips[*]}"
        write_managed_file "$conf_file" 0644 "$conf_content"
        run_cmd systemctl restart systemd-resolved
        log_ok "Updated systemd-resolved DNS to: ${dns_ips[*]}"
        add_summary "DNS      : ${dns_ips[*]} (systemd-resolved)"
    else
        log_info "Configuring DNS via /etc/resolv.conf (${dns_ips[*]})..."
        local resolv_content="# Managed by vps-init (${VPS_INIT_VERSION})"
        local ip
        for ip in "${dns_ips[@]}"; do
            resolv_content+=$'\n'"nameserver ${ip}"
        done
        if [[ -L /etc/resolv.conf ]]; then
            log_warn "/etc/resolv.conf is a symlink ($(readlink -f /etc/resolv.conf)); skipping direct overwrite to avoid breaking network manager."
            add_summary "DNS      : skipped (symlinked /etc/resolv.conf)"
        else
            write_managed_file /etc/resolv.conf 0644 "$resolv_content"
            add_summary "DNS      : ${dns_ips[*]} (/etc/resolv.conf)"
        fi
    fi
}

run_module_network() {
    log_step "Module 3/5: Network Tuning"
    _net_configure_sysctl_bbr
    _net_configure_dns
}
