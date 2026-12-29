# VPS Init (`cloud-init`)

面向 **Debian / Ubuntu (APT)** 的模块化 VPS 一键初始化脚本：
- 仓库按模块组织维护，通过纯 Bash 脚本本地构建为**单个零依赖发布文件** [`dist/init.sh`](dist/init.sh)（连同校验文件提交在仓库中）。
- **不绑定 GitHub**：可直接挂载在自建 Git（Gitea / GitLab）、静态工具站、Nginx、对象存储或通过 zip 上传发布。
- **双模式使用**：默认启动 `whiptail` 图形勾选框/输入框向导（兼容 `curl | sudo bash` 管道执行）；支持 CLI 参数与环境变量实现全自动无人值守。
- **安全防锁死 & 幂等可重入**：修改前自动备份到 `/var/backups/vps-init/<时间戳>/`，重复运行不叠加垃圾配置。

---

## 快速使用（工具站一键 `curl`）

将 [`dist/init.sh`](dist/init.sh) 上传到你的工具站（例如 `https://tools.example.com/init.sh`）后，在新购入的 VPS 上执行：

### 1. 交互式图形向导（默认）

```bash
curl -fsSL https://tools.example.com/init.sh | sudo bash
```

运行后会弹出 `whiptail` 图形勾选框与输入框，可直观选择模块、输入目标 SSH 端口（UFW 和 Fail2ban 会自动同步放行与保护）、粘贴 SSH 公钥并预览完整执行计划后确认开始。

### 2. 全自动无人值守模式（推荐收藏为个人快捷命令）

```bash
curl -fsSL https://tools.example.com/init.sh | sudo bash -s -- \
  --yes \
  --ssh-port 2222 \
  --user ops \
  --ssh-key "ssh-ed25519 AAAA... your-comment" \
  --hostname vps-edge-01
```

### 3. 预演模式（仅查看将执行的操作，不改动系统）

```bash
curl -fsSL https://tools.example.com/init.sh | sudo bash -s -- --dry-run --yes --ssh-port 2222
```

---

## 功能模块与默认配置

| 模块 | 默认启用 | 核心内容 |
| :--- | :---: | :--- |
| **1. `system` 系统基础** | 是 | 非交互式 `apt upgrade`、时区默认 **`UTC`**、可选修改 Hostname（同步 `/etc/hosts`）、智能自动 Swap（已有 swap 则幂等跳过） |
| **2. `security` 安全加固** | 是 | 可选创建免密 `sudo` 普通用户（`visudo -cf` 校验）、手动粘贴/传参导入 SSH 公钥、SSH 端口自定义、**防锁死保护**、**默认启用 UFW（自动放行所选 SSH 端口 + 默认 `80,443`）**、**默认启用 Fail2ban**（同步 SSH 端口，兼容 Debian 12+ / Ubuntu 24.04 `systemd` 后端） |
| **3. `network` 网络调优** | 是 | 开启 BBR + `fq` 拥塞控制与稳妥的 TCP `sysctl` 参数（`/etc/sysctl.d/99-vps-init.conf`）、可选自定义 DNS（自动适配 `systemd-resolved`） |
| **4. `tools` 常用工具与终端** | 是 | 安装 `curl wget git vim tmux htop jq unzip rsync ncdu mtr-tiny net-tools dnsutils` 等常用工具；使用标记块幂等注入轻量 Bash / vim / tmux 配置（不装 Zsh） |
| **5. `docker` 容器环境** | 是 | 官方源安装 Docker Engine + Compose v2、使用 `jq` 安全合并 `/etc/docker/daemon.json` 开启日志轮转（默认 `20m x 3`）、将新建用户加入 `docker` 组 |

### SSH 防锁死机制

1. 写入 `/etc/ssh/sshd_config.d/00-vps-init.conf`（`00-` 优先于云镜像自带的 `50-cloud-init.conf`），同时自动兼容 Ubuntu 22.10+ / 24.04 的 `ssh.socket`。
2. **仅当确认目标登录账号已存在格式合法的 SSH 公钥时**，才会关闭 `PasswordAuthentication`；否则自动保留密码登录并输出醒目警告。
3. 默认 `PermitRootLogin prohibit-password`；仅在同时指定 `--disable-root-ssh` 且已创建带合法公钥的普通 sudo 用户时，才会禁止 root SSH 登录。
4. 每次改动后强制运行 `sshd -t` 校验语法，失败则自动回滚并中止重启。
5. UFW 在 `enable` 前必定先放行选定的 SSH 端口。
6. 初始化完成后输出新终端测试命令（`ssh -p <端口> <用户>@<IP>`），建议验证可正常登录后再关闭当前会话。

---

## 常用 CLI 参数与环境变量

所有核心选项均支持 CLI 参数和 `VPS_INIT_*` 环境变量（CLI 优先于环境变量）：

| CLI 参数 | 环境变量 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `-y`, `--yes` | `VPS_INIT_YES=1` | `0` | 非交互式静默执行 |
| `--dry-run` | `VPS_INIT_DRY_RUN=1` | `0` | 预演模式，不修改系统 |
| `--modules LIST` | - | 全部 5 个 | 仅执行指定模块（如 `system,security`） |
| `--skip-<mod>` | - | - | 跳过指定模块（如 `--skip-docker`） |
| `--timezone TZ` | `VPS_INIT_TIMEZONE` | `UTC` | 系统时区 |
| `--hostname NAME` | `VPS_INIT_HOSTNAME` | 保持原值 | 主机名 |
| `--swap SPEC` | `VPS_INIT_SWAP` | `auto` | `auto` / `off` / `1G` / `2G` / MB 数值 |
| `--ssh-port PORT` | `VPS_INIT_SSH_PORT` | 当前端口（通常 `22`） | SSH 端口，UFW 与 Fail2ban 自动同步 |
| `--user NAME` | `VPS_INIT_USER` | 空（不创建） | 新建普通 sudo 用户 |
| `--ssh-key KEY` | `VPS_INIT_SSH_KEY` | 空 | SSH 公钥字符串（可重复传多次） |
| `--keep-password-auth` | `VPS_INIT_DISABLE_PASSWORD_AUTH=0` | 禁用（有公钥时） | 保留 SSH 密码登录 |
| `--disable-root-ssh` | `VPS_INIT_DISABLE_ROOT_SSH=1` | `0` | 彻底禁止 root SSH 登录（需 `--user` + 公钥） |
| `--ufw-ports LIST` | `VPS_INIT_UFW_PORTS` | `80,443` | 除 SSH 外额外放行的 UFW 端口 |
| `--no-ufw` | `VPS_INIT_ENABLE_UFW=0` | 启用 | 跳过 UFW 配置 |
| `--no-fail2ban` | `VPS_INIT_ENABLE_FAIL2BAN=0` | 启用 | 跳过 Fail2ban |
| `--no-bbr` | `VPS_INIT_ENABLE_BBR=0` | 启用 | 跳过 BBR 与 sysctl 调优 |
| `--dns LIST` | `VPS_INIT_DNS` | 保持原值 | 自定义 DNS（如 `1.1.1.1,8.8.8.8`） |
| `--no-shell-config` | `VPS_INIT_CONFIGURE_SHELL=0` | 启用 | 仅装工具，不改 `.bashrc`/`.vimrc`/`.tmux.conf` |
| `--no-apt-upgrade` | `VPS_INIT_APT_UPGRADE=0` | 启用 | 跳过 `apt-get upgrade` |

完整帮助可通过 `bash dist/init.sh --help` 查看。

---

## 目录结构与本地开发/构建

```text
.
├── Makefile                  # make build / make check / make clean
├── scripts/
│   └── build.sh              # 纯 Bash 本地打包器（无平台依赖）
├── dist/
│   ├── init.sh               # 打包成品（已提交进 git，可直接挂载工具站）
│   └── init.sh.sha256        # 成品 SHA-256 校验和
├── src/
│   ├── main.sh               # 入口、参数解析、双模式调度
│   ├── lib/
│   │   ├── core.sh           # 日志、OS 检测、备份、幂等文件写入
│   │   ├── validate.sh       # 输入校验与规范化
│   │   └── ui.sh             # whiptail 图形勾选框向导 + 文本降级
│   └── modules/
│       ├── 01_system.sh      # 系统基础
│       ├── 02_security.sh    # 安全加固
│       ├── 03_network.sh     # 网络调优
│       ├── 04_tools.sh       # 常用工具与轻量终端
│       └── 05_docker.sh      # Docker 环境
└── tests/
    └── check.sh              # 语法检查、打包一致性、单元测试、dry-run 验证
```

### 本地修改后重新构建与验证

```bash
# 重新打包 dist/init.sh 与 dist/init.sh.sha256
make build

# 运行完整校验（语法、一致性、单元测试、dry-run 端到端测试）
make check
```

> 即使脱离 Git（例如打包成 `.zip` 上传到服务器构建），直接运行 `bash scripts/build.sh` 也能正常生成 `dist/init.sh`。

### 工具站挂载建议

只需托管 `dist/init.sh`（以及可选的 `dist/init.sh.sha256`）为普通静态文件，确保 HTTP 响应头为纯文本（如 `Content-Type: text/plain; charset=utf-8`）。如果需要强校验执行：

```bash
curl -fsSL https://tools.example.com/init.sh -o init.sh
curl -fsSL https://tools.example.com/init.sh.sha256 | sha256sum -c -
sudo bash init.sh
```
