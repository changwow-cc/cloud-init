# shellcheck shell=bash
# Module 05: Docker Engine + Docker Compose v2 + daemon.json log rotation

_docker_install_engine() {
    if command -v docker >/dev/null 2>&1; then
        log_info "Docker is already installed ($(docker --version 2>/dev/null || echo present)); skipping engine install."
        # Ensure compose plugin is present if apt repo is configured
        if ! docker compose version >/dev/null 2>&1; then
            log_info "Installing docker-compose-plugin..."
            apt_install docker-compose-plugin || log_warn "Could not install docker-compose-plugin automatically."
        fi
        return 0
    fi

    local distro="$OS_ID"
    if [[ "$distro" != "debian" && "$distro" != "ubuntu" ]]; then
        distro="debian"
    fi

    local codename="${OS_CODENAME:-}"
    if [[ -z "$codename" ]] && command -v lsb_release >/dev/null 2>&1; then
        codename="$(lsb_release -cs 2>/dev/null || true)"
    fi
    [[ -n "$codename" ]] || die "Cannot determine OS codename for Docker repository."

    local arch
    arch="$(dpkg --print-architecture)"

    log_info "Adding official Docker APT repository (${distro} ${codename} ${arch})..."
    apt_install ca-certificates curl gnupg

    local keyring="/etc/apt/keyrings/docker.asc"
    local repo_file="/etc/apt/sources.list.d/docker.list"
    local repo_line="deb [arch=${arch} signed-by=${keyring}] https://download.docker.com/linux/${distro} ${codename} stable"

    if is_dry_run; then
        log_info "[dry-run] Fetch Docker GPG key -> ${keyring}"
        log_info "[dry-run] Write ${repo_file}: ${repo_line}"
        log_info "[dry-run] Install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"
        return 0
    fi

    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -f "$keyring" ]]; then
        curl -fsSL "https://download.docker.com/linux/${distro}/gpg" -o "$keyring"
        chmod a+r "$keyring"
    fi

    write_managed_file "$repo_file" 0644 "$repo_line"

    # Force APT update to load the newly added Docker repo
    APT_UPDATED=0
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    log_ok "Docker Engine and Compose v2 installed."
}

_docker_configure_daemon() {
    local max_size="${OPT_DOCKER_LOG_MAX_SIZE:-20m}"
    local max_file="${OPT_DOCKER_LOG_MAX_FILE:-3}"
    local daemon_file="/etc/docker/daemon.json"

    apt_install jq

    if is_dry_run; then
        log_info "[dry-run] Merge log-driver=json-file (max-size=${max_size}, max-file=${max_file}) into ${daemon_file}"
        return 0
    fi

    mkdir -p /etc/docker
    local base_json="{}"
    if [[ -s "$daemon_file" ]]; then
        if jq empty "$daemon_file" >/dev/null 2>&1; then
            base_json="$(cat "$daemon_file")"
        else
            log_warn "Existing ${daemon_file} is not valid JSON; backing up and replacing."
            backup_file "$daemon_file"
            base_json="{}"
        fi
    fi

    local merged_json
    merged_json="$(printf '%s\n' "$base_json" | jq \
        --arg ms "$max_size" \
        --arg mf "$max_file" \
        '. + {"log-driver": "json-file", "log-opts": ((.["log-opts"] // {}) + {"max-size": $ms, "max-file": $mf})}')"

    local changed=0
    local tmp
    tmp="$(mktemp)"
    printf '%s\n' "$merged_json" > "$tmp"
    if [[ ! -f "$daemon_file" ]] || ! cmp -s "$tmp" "$daemon_file"; then
        backup_file "$daemon_file"
        mv "$tmp" "$daemon_file"
        chmod 0644 "$daemon_file"
        changed=1
        log_ok "Configured Docker log rotation in ${daemon_file} (${max_size} x ${max_file})."
    else
        rm -f "$tmp"
        log_info "Docker daemon.json already configured."
    fi

    if has_systemd; then
        run_cmd systemctl enable docker
        if [[ "$changed" -eq 1 ]] || ! systemctl is-active --quiet docker 2>/dev/null; then
            run_cmd systemctl restart docker
        fi
    fi
}

_docker_grant_user_access() {
    local user="${OPT_CREATE_USER:-}"
    [[ -z "$user" ]] && return 0

    if is_dry_run; then
        log_info "[dry-run] usermod -aG docker ${user}"
        return 0
    fi

    if id "$user" >/dev/null 2>&1 && getent group docker >/dev/null 2>&1; then
        usermod -aG docker "$user"
        log_ok "Added '${user}' to docker group."
    fi
}

run_module_docker() {
    log_step "Module 5/5: Docker Engine & Compose v2"
    _docker_install_engine
    _docker_configure_daemon
    _docker_grant_user_access

    if is_dry_run; then
        add_summary "Docker   : Engine + Compose v2 + log rotation ${OPT_DOCKER_LOG_MAX_SIZE}x${OPT_DOCKER_LOG_MAX_FILE} (dry-run)"
    else
        local ver compose_ver
        ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',' || echo installed)"
        compose_ver="$(docker compose version --short 2>/dev/null || echo installed)"
        add_summary "Docker   : ${ver} | Compose ${compose_ver} | logs ${OPT_DOCKER_LOG_MAX_SIZE}x${OPT_DOCKER_LOG_MAX_FILE}"
    fi
}
