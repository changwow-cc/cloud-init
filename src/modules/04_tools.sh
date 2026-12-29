# shellcheck shell=bash
# Module 04: Common CLI tools & lightweight Bash / vim / tmux configuration (no Zsh)

_tools_install_packages() {
    if [[ "${OPT_INSTALL_TOOLS:-1}" -ne 1 ]]; then
        log_info "Skipping CLI tools installation."
        return 0
    fi

    local core_pkgs=(
        curl
        wget
        git
        vim
        tmux
        htop
        jq
        unzip
        rsync
        ca-certificates
        gnupg
        lsb-release
        net-tools
        dnsutils
    )
    apt_install "${core_pkgs[@]}"

    # Helpful extras (best-effort so minimal mirrors never fail the whole run)
    local extra_pkgs=(ncdu mtr-tiny)
    local pkg
    for pkg in "${extra_pkgs[@]}"; do
        apt_install "$pkg" || log_warn "Optional package '${pkg}' unavailable; skipped."
    done

    log_ok "Common CLI tools installed."
    add_summary "Tools    : curl, git, vim, tmux, htop, jq, rsync, dnsutils, ..."
}

_tools_apply_configs_for_home() {
    local user="$1"
    local home="$2"
    local owner="${user}:${user}"

    local bash_block
    bash_block='export HISTSIZE=10000
export HISTFILESIZE=20000
export HISTCONTROL=ignoreboth:erasedups
export HISTTIMEFORMAT="%F %T "
shopt -s histappend checkwinsize 2>/dev/null || true

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    PS1="\[\033[01;31m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]# "
else
    PS1="\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ "
fi

alias ll="ls -alFh --color=auto"
alias la="ls -A --color=auto"
alias l="ls -CF --color=auto"
alias grep="grep --color=auto"
alias gs="git status -sb"
alias dps="docker ps --format \"table {{.Names}}\t{{.Status}}\t{{.Ports}}\""
alias ports="ss -tulnp"'

    local vim_block
    vim_block='set nocompatible
syntax on
set number
set encoding=utf-8
set tabstop=4
set shiftwidth=4
set expandtab
set autoindent
set hlsearch
set incsearch
set ignorecase
set smartcase
set showcmd
set laststatus=2
set pastetoggle=<F2>'

    local tmux_block
    tmux_block='set -g mouse on
set -g default-terminal "screen-256color"
set -g history-limit 20000
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on
bind | split-window -h -c "#{pane_current_path}"
bind - split-window -v -c "#{pane_current_path}"
set -g status-bg colour235
set -g status-fg colour136
set -g status-right "%Y-%m-%d %H:%M %Z"'

    ensure_managed_block "${home}/.bashrc" "bash" "$bash_block" "$owner"
    ensure_managed_block "${home}/.vimrc" "vim" "$vim_block" "$owner"
    ensure_managed_block "${home}/.tmux.conf" "tmux" "$tmux_block" "$owner"
}

_tools_configure_shell() {
    if [[ "${OPT_CONFIGURE_SHELL:-1}" -ne 1 ]]; then
        log_info "Skipping lightweight Bash/vim/tmux configuration (--no-shell-config)."
        return 0
    fi

    local targets=("root")
    if [[ -n "${OPT_CREATE_USER:-}" ]]; then
        if is_dry_run || id "$OPT_CREATE_USER" >/dev/null 2>&1; then
            targets+=("$OPT_CREATE_USER")
        fi
    fi

    local user home
    for user in "${targets[@]}"; do
        if [[ "$user" == "root" ]]; then
            home="/root"
        else
            home="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || printf '/home/%s' "$user")"
        fi
        log_info "Applying lightweight Bash / vim / tmux config for '${user}' (${home})..."
        _tools_apply_configs_for_home "$user" "$home"
    done

    log_ok "Lightweight Bash / vim / tmux configuration applied (for: ${targets[*]})."
    add_summary "Shell    : lightweight Bash + vim + tmux (users: ${targets[*]})"
}

run_module_tools() {
    log_step "Module 4/5: Common CLI Tools & Lightweight Shell"
    _tools_install_packages
    _tools_configure_shell
}
