# VPS Init (`cloud-init`)

面向 Debian 和 Ubuntu 的 VPS 初始化脚本。源码按模块维护，发布时打包成 [dist/init.sh](dist/init.sh) 和 [SHA-256 校验文件](dist/init.sh.sha256)。可通过自建 Git、静态站点或文件传输分发。

**本版默认保留已有 SSH 认证策略。** 指定新端口时先保留旧监听。只有明确要求时才关闭密码认证、禁用 root SSH、向 root 写入公钥或修改已有账号的权限。

## 真机测试

首次测试建议使用有云控制台或救援入口的测试机，保留当前 SSH 窗口。若要使用 2222 端口，先在云安全组放行对应的 TCP 入站连接。脚本只管理本机 UFW，无法检查云安全组、外部防火墙或端口转发。

### 1. 核对发布文件并预演

把 `dist/init.sh` 和 `dist/init.sh.sha256` 放在服务器的同一个目录。下列命令均在该目录执行。校验文件需要取自可信渠道。

```bash
sha256sum -c init.sh.sha256 &&
bash init.sh --version &&
sudo bash init.sh --yes --dry-run --modules security --ssh-port 2222
```

先检查预演里的当前端口、保留端口、UFW 和 Fail2ban 计划。预演不会安装软件、写配置、修改账户或重启服务。实际监听和服务状态要在正式执行时检查。

### 2. 只运行安全模块

下面假设当前 SSH 端口是 22，要创建一个全新的 `ops` 账号，并已将**公钥文件** `ops.pub` 放在同一目录。私钥始终留在客户端。新账号会获得免密 sudo 权限。仅测试端口迁移时可以同时去掉 `--user` 和 `--ssh-key`。

```bash
sudo bash init.sh --yes --modules security \
  --ssh-port 2222 --user ops --ssh-key "$(cat ./ops.pub)"
```

默认还会启用 UFW 并放行 TCP 80、443。已有其他服务时用 `--ufw-ports` 列出相关端口，或者指定 `--no-ufw` 自行管理防火墙。仅额外放行 SSH 可用 `--ufw-ports ""`。

检查原窗口中的状态。普通 sshd 和 systemd 的 ssh.socket 都可能持有监听端口。

```bash
sudo sshd -t
sudo sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication) '
sudo ss -lntp
sudo ufw status verbose
sudo fail2ban-client status sshd
```

### 3. 从客户端新开窗口验证

将示例地址换成 VPS 公网地址。指定第 2 步公钥对应的私钥，只用密钥认证测试。

```bash
ssh -i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -p 2222 ops@203.0.113.10
```

在新会话执行 `sudo -n id -u`，应输出 `0`。登录失败或提权失败时，**保留原会话，不执行收尾步骤**。检查安全组、监听端口、密钥及服务日志。

### 4. 验证成功后按需收尾

在新端口会话中进入发布文件所在目录。只撤销旧监听可以执行下面的命令。

```bash
sudo bash init.sh --yes --modules security --ssh-port 2222 --finalize-ssh-port
```

该操作要求目标端口已经在监听。它会移除脚本配置中的其他监听端口，并尝试清理带有 `vps-init-ssh` 标记的旧 UFW 规则。管理员自行配置的端口和防火墙规则需要单独检查。若主配置仍显式设置其他 SSH 端口，脚本会中止收尾并恢复文件。

如果还需要禁用密码和 root SSH，确认刚才已通过对应密钥登录，使用同一份公钥执行下面的命令。已有用户需要显式授权。

```bash
sudo bash init.sh --yes --modules security --ssh-port 2222 \
  --user ops --allow-existing-user --ssh-key "$(cat ./ops.pub)" \
  --disable-password-auth --disable-root-ssh
```

再次新开窗口验证密钥登录和 sudo。确认无误后再关掉原窗口。如果前一步使用了 `--no-ufw`、`--no-fail2ban` 或自定义 `--ufw-ports`，后续执行也要带上同样的参数。

## 交互和无人值守

直接运行 `sudo bash init.sh` 进入向导。默认勾选五个模块，使用 whiptail，缺失时会尝试安装，也支持文本模式。通过自己的工具站执行时可用 `curl -fsSL https://tools.example.com/init.sh | sudo bash`。首次使用建议先下载、检查和校验文件。

使用 `--yes` 跳过向导。以下命令演示运行其余四个模块，包含软件升级和 Docker 安装。

```bash
sudo bash init.sh --yes --modules system,network,tools,docker --hostname vps-edge-01
```

| 模块 | 默认操作 |
| --- | --- |
| `system` | 非交互式 APT 升级、UTC 时区、可选主机名、自动 Swap。已有活动 Swap 会跳过。Btrfs 使用原生 `btrfs filesystem mkswapfile`，不支持时给出警告并跳过。 |
| `security` | 可选免密 sudo 用户和公钥、SSH 配置、UFW、Fail2ban。迁移时保护新旧 SSH 端口。 |
| `network` | 内核支持时启用 BBR 和 fq，写入 TCP sysctl，可选 DNS。 |
| `tools` | 安装常用命令行工具，用标记块更新 Bash、Vim 和 tmux 配置。 |
| `docker` | 安装 Docker Engine 和 Compose，配置新容器的日志轮转，为指定用户添加 docker 组权限。变更守护进程配置可能重启 Docker。 |

## SSH 和回滚边界

- `--user` 会配置免密 sudo。对已有普通用户重复执行需带 `--allow-existing-user`。启用 Docker 模块时还会赋予 docker 组权限。请只指定可信的管理员账号。
- `--ssh-key` 仅接受能由 `ssh-keygen` 解析的普通 OpenSSH 公钥。脚本按密钥内容去重，拒绝把已有受限公钥再添加成无限制条目。默认仅写入指定用户的 `authorized_keys`。向 root 导入需显式指定 `--install-root-key`。
- 新建用户时不会设置密码。未提供公钥时不会据此关闭原有登录方式。默认保留现有设置，包括之前已禁用的密码或 root 登录。要关闭密码或 root 登录，必须提供公钥。脚本检查安装结果、`sshd -t`、有效配置和目标账户的登录限制。禁用 root SSH 前还会检查普通账号的免密 sudo。只有实际从客户端登录才能确认私钥和网络路径可用。
- SSH 配置写入 `/etc/ssh/sshd_config.d/00-vps-init.conf`。缺少 Include 时只引入该文件。对使用 ssh.socket 的机器，变更端口时写入单独的 `zz-vps-init.conf`。存在自定义绑定地址时，请人工核对配置。
- 在 SSH 和 UFW 调整期间，如果配置检查、服务重载、监听检查或防火墙命令失败，脚本会尝试恢复主配置、SSH 片段、socket 片段和相关 UFW 文件，并重载受影响服务。备份位于 `/var/backups/vps-init/` 的独立子目录，日志默认为 `/var/log/vps-init.log`。
- Docker 使用其他日志驱动时保留原配置。无效 JSON 会中止操作。支持 `dockerd --validate` 时先验证候选配置。重启失败会尝试恢复原文件和之前处于活动状态的服务。
- 回滚范围限于上述配置。已安装的软件、用户、sudo 权限、公钥和其他模块的变更不会整体撤销。断电、强制杀进程或服务本身无法恢复时，需要借助保留的会话或云控制台处理。

## 常用参数

完整帮助见 `bash dist/init.sh --help`。开关环境变量使用 `0` 或 `1`。

| CLI | 环境变量 | 默认值或用途 |
| --- | --- | --- |
| `-y`, `--yes` | `VPS_INIT_YES` | 跳过向导 |
| `--dry-run` | `VPS_INIT_DRY_RUN` | 仅预演 |
| `--modules LIST` | — | 默认全部，逗号分隔 |
| `--skip-<mod>` | — | 跳过指定模块 |
| `--timezone TZ` | `VPS_INIT_TIMEZONE` | `UTC` |
| `--hostname NAME` | `VPS_INIT_HOSTNAME` | 保持原值 |
| `--swap SPEC` | `VPS_INIT_SWAP` | `auto`、`off`、`1G` 或 MB 数值 |
| `--ssh-port PORT` | `VPS_INIT_SSH_PORT` | 当前端口 |
| `--finalize-ssh-port` | `VPS_INIT_FINALIZE_SSH_PORT` | 默认关闭，需显式提供已测试的目标端口 |
| `--user NAME` | `VPS_INIT_USER` | 默认不创建 |
| `--allow-existing-user` | `VPS_INIT_ALLOW_EXISTING_USER` | 默认拒绝修改已有账号 |
| `--ssh-key KEY` | `VPS_INIT_SSH_KEY` | 可重复传入，环境变量可用换行分隔 |
| `--install-root-key` | `VPS_INIT_INSTALL_ROOT_KEY` | 默认关闭，不能与禁用 root 登录同时使用 |
| `--keep-password-auth` | `VPS_INIT_DISABLE_PASSWORD_AUTH=0` | 默认保留原设置 |
| `--disable-password-auth` | `VPS_INIT_DISABLE_PASSWORD_AUTH=1` | 关闭密码和键盘交互认证，需提供公钥 |
| `--disable-root-ssh` | `VPS_INIT_DISABLE_ROOT_SSH` | 默认关闭，需提供普通账号与公钥 |
| `--ufw-ports LIST` | `VPS_INIT_UFW_PORTS` | `80,443`，也支持 `51820/udp` 等 |
| `--no-ufw` | `VPS_INIT_ENABLE_UFW=0` | 跳过 UFW |
| `--no-fail2ban` | `VPS_INIT_ENABLE_FAIL2BAN=0` | 跳过 Fail2ban |
| `--no-bbr` | `VPS_INIT_ENABLE_BBR=0` | 跳过 BBR 和 sysctl |
| `--dns LIST` | `VPS_INIT_DNS` | 默认保持原值，逗号分隔 IPv4 或 IPv6 |
| `--no-shell-config` | `VPS_INIT_CONFIGURE_SHELL=0` | 跳过终端配置 |
| `--no-apt-upgrade` | `VPS_INIT_APT_UPGRADE=0` | 跳过系统升级 |
| `--docker-log-size SZ` | `VPS_INIT_DOCKER_LOG_MAX_SIZE` | `20m` |
| `--docker-log-files N` | `VPS_INIT_DOCKER_LOG_MAX_FILE` | `3` |

## 本地构建和验证

维护入口是 `src/main.sh`，通用函数和 SSH 逻辑位于 `src/lib/`，五个模块位于 `src/modules/`。修改源码或 [VERSION](VERSION) 后执行：

```bash
make build
make check
```

`scripts/build.sh` 从源码和固定版本生成发布文件，使用 `sha256sum` 或 `shasum` 计算校验和，无需 Git。可通过 `VPS_INIT_BUILD_VERSION` 覆盖版本。

`make check` 在临时目录重新构建并比较已提交的两个文件，不会先覆盖 `dist/`。验证包含 Bash 语法、输入校验、授权边界、发布包预演和故障回滚。需要 Bash 和 `ssh-keygen`。有 ShellCheck、Vim、可用的 sshd 和 jq 时还会执行相应检查。服务和防火墙操作在测试中使用模拟命令，测试不会启动 SSH 监听或修改本机系统配置。
