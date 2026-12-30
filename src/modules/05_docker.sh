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

DOCKER_DAEMON_FILE=/etc/docker/daemon.json
DOCKER_WAS_ACTIVE=0
DOCKER_LOG_RESULT=""

_docker_recover() {
    if [[ "$DOCKER_WAS_ACTIVE" == 1 ]]; then
        systemctl restart docker && systemctl is-active --quiet docker
    fi
}

_docker_configure_daemon() {
    local max_size="$OPT_DOCKER_LOG_MAX_SIZE" max_file="$OPT_DOCKER_LOG_MAX_FILE"
    local daemon_file="$DOCKER_DAEMON_FILE" base_json='{}' driver merged_json tmp
    apt_install jq
    DOCKER_LOG_RESULT="logs ${max_size}x${max_file} for new containers"
    if is_dry_run; then
        log_info "[dry-run] Configure json-file log rotation if compatible ($max_size x $max_file)"
        return 0
    fi

    if [[ -s "$daemon_file" ]]; then
        base_json="$(jq -e -s 'if length == 1 and (.[0] | type == "object") then .[0] else error("Expected one JSON object") end' "$daemon_file")" \
            || die "Invalid $daemon_file. Existing file left untouched."
    fi
    driver="$(jq -r '.["log-driver"] // "json-file"' <<< "$base_json")"
    if [[ "$driver" != json-file ]]; then
        DOCKER_LOG_RESULT="preserved $driver logging"
        log_warn "Docker uses $driver. Keeping its existing driver and options."
        return 0
    fi
    merged_json="$(jq --arg ms "$max_size" --arg mf "$max_file" '
        .["log-driver"] = "json-file" |
        .["log-opts"] = ((.["log-opts"] // {}) + {"max-size": $ms, "max-file": $mf})
    ' <<< "$base_json")" || die "Invalid Docker logging options. File left untouched."
    if [[ -f "$daemon_file" ]] && jq -e --argjson wanted "$merged_json" '. == $wanted' "$daemon_file" >/dev/null; then
        log_info "Docker logging already configured."
        if has_systemd; then systemctl enable --now docker; fi
        return 0
    fi

    mkdir -p "$(dirname "$daemon_file")"
    tmp="$(mktemp "${daemon_file}.tmp.XXXXXXXX")"
    if [[ -f "$daemon_file" ]]; then
        cp -p "$daemon_file" "$tmp"
    fi
    printf '%s\n' "$merged_json" > "$tmp"
    if command -v dockerd >/dev/null && dockerd --help 2>&1 | grep -F -- '--validate' >/dev/null; then
        if ! dockerd --validate --config-file "$tmp"; then
            rm -f "$tmp"
            die "Docker rejected the candidate config. Existing file left untouched."
        fi
    fi

    DOCKER_WAS_ACTIVE=0
    if has_systemd && systemctl is-active --quiet docker; then DOCKER_WAS_ACTIVE=1; fi
    begin_config_change _docker_recover "$daemon_file"
    mv "$tmp" "$daemon_file"
    if has_systemd; then
        systemctl restart docker
        systemctl is-active --quiet docker || die "Docker did not become active."
        systemctl enable docker
    fi
    commit_config_change
    log_ok "Configured Docker log rotation for new containers ($max_size x $max_file)."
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
        compose_ver="$(docker compose version --short 2>/dev/null || echo unavailable)"
        add_summary "Docker   : ${ver} | Compose ${compose_ver} | $DOCKER_LOG_RESULT"
    fi
}
