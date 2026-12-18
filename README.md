# XOps · 小型 Linux 运维工具

一个 Bash 文件，两个中文菜单：**SSH 登录管理**和**机器性能测试**。XOps 不常驻，打开菜单不会下载任何测试程序。Geekbench、NQ 和 TQ 都会先说明影响，确认后才下载运行。

```text
  XOps  v0.2.0   /   vps · x86_64

  1  SSH 登录管理       公钥 · 授权 · 禁用密码
  2  机器性能测试       系统 · GB 系列 · CPU · 磁盘 · NQ · TQ

  0  退出
```

## 快速使用

在 Linux 服务器上以**需要登录的账户**运行。更新时先退出旧版菜单，下方命令会覆盖当前目录的 `xops.sh`：

```bash
curl -fsSL https://raw.githubusercontent.com/xiaowork-dev/xiaowork-ops/main/xops.sh -o xops.sh && bash xops.sh
```

已下载新版时直接运行 `bash xops.sh`，用 `bash xops.sh --version` 检查版本。

如果服务器无法访问 GitHub，可以在自己的电脑上下载并上传这一个文件。将 `alice@HOST` 换成实际的用户名和主机地址。

```bash
gh repo clone xiaowork-dev/xiaowork-ops
cd xiaowork-ops
scp xops.sh alice@HOST:~/xops.sh
ssh -t alice@HOST 'bash ~/xops.sh'
```

非默认端口用 `scp -P 端口`、`ssh -p 端口`。无需在服务器上保存 GitHub 令牌。菜单输入 `0` 返回或退出，也可以直接运行下方命令。

## 01 · 从密码切换到密钥

1. **在自己的电脑上**运行 `bash xops.sh keygen`（Linux、Git Bash 等），按提示设置密钥口令。已有密钥可跳过。新密钥保存在 `~/.ssh/xops_ed25519`，**只复制以 `ssh-ed25519` 开头的 `.pub` 公钥**，不要发送私钥。Windows PowerShell 也可用 `ssh-keygen -t ed25519` 在本地生成。
2. **在服务器上**以目标账户运行 `bash xops.sh add-key`，粘贴公钥并核对指纹。`bash xops.sh status` 查看全局配置；仅当公钥登录未开启时运行 `bash xops.sh enable`。SSH 菜单只在处理系统策略时请求管理员权限，不要用 `sudo` 给普通用户生成或添加密钥。
3. **保留原会话，先确认能使用服务商的救援控制台。** 运行 `bash xops.sh lock`。出现提示后，从另一终端用同一账户建立一条新连接（按实际情况修改路径、端口和地址）：

   ```bash
   ssh -S none -o PreferredAuthentications=publickey -o IdentitiesOnly=yes -i ~/.ssh/xops_ed25519 -p 22 alice@HOST
   ```

4. 登录成功后回到原窗口按回车。脚本会核验本次操作之后的新公钥登录记录；核验通过才临时禁用密码和键盘交互。**保留原窗口，再新建一次密钥连接**。确认能登录后，在原窗口输入 **`y` 或 `Y`** 并回车保存。保存前会复查策略，保存或撤回后会显示当前全局登录设置。
   - 输入 `n` 或 `N` 回车立即撤回。其他输入（包括空回车）可以重试，但不会重置 120 秒倒计时。
   - 超时或断线会撤回；另有独立的 180 秒 systemd 定时器应对终端意外中断。定时器不能跨重启，请勿在确认期间重启。
5. 如需撤销，运行 `bash xops.sh restore`。它只移除未被手工修改的 XOps 禁用策略，恢复原来的密码设置，不会强制开启密码，也不会删除密钥。

> 禁用操作影响整台服务器上的所有 SSH 用户，也会关闭依赖键盘交互的验证码等方式。请先为所有用户准备可用密钥。它不修改账户密码、sudo、`PermitRootLogin` 或其他认证方式。服务器上生成密钥的选项仅供确有需要时使用：请通过安全渠道取回私钥并在本机验证后，从服务器移除私钥副本。

| 命令（`bash xops.sh …`） | 用途 |
| --- | --- |
| `ssh` / `bench` | 打开对应子菜单 |
| `keygen` | 生成带口令提示的 Ed25519 密钥，不覆盖现有文件，不自动授权 |
| `add-key [文件.pub]` | 粘贴或读取一行公钥，按指纹去重，追加到当前用户的 `~/.ssh/authorized_keys` |
| `keys` / `status` | 查看公钥指纹 / SSH 服务端全局配置 |
| `enable` | 如有需要，开启全局公钥认证 |
| `lock` / `restore` | 验证后禁用密码和键盘交互 / 撤销该操作 |
| `--help` / `--version` | 查看命令说明 / 版本 |

### SSH 支持范围

- 以 Ubuntu 22.04/24.04、Debian 12 等采用 **systemd + OpenSSH** 默认配置的 Linux 系统为目标。需要 Bash、OpenSSH、GNU coreutils、`flock`、`journalctl`、`systemd-run` 等。普通用户修改全局配置需要 `sudo`。
- 只管理 `/etc/ssh/sshd_config.d/00-xops-pubkey.conf` 和 `00-xops-password.conf`，不重写 `sshd_config`。修改后先用 `sshd -t`、`sshd -T` 检查再重载 `ssh` 或 `sshd`，不重启服务。默认使用 `/etc/ssh/sshd_config`；自定义启动参数、端口转发至其他守护进程等场景请手工管理。
- 需要主配置在冲突项之前 `Include /etc/ssh/sshd_config.d/*.conf`。若存在 `Match`、嵌套 Include、组合认证、日志不可用等风险，脚本会拒绝自动禁用密码。仅支持默认授权文件路径；其他路径请先核对 `status` 输出。
- 出现意外时，保持已连接的会话，在控制台检查 `sudo /usr/sbin/sshd -t` 和 `sudo journalctl -u ssh -u sshd`。必要时只将 `00-xops-password.conf` 移出加载目录，校验通过后再重载实际的 SSH 服务。

## 02 · 机器性能测试

主菜单选择 **`2`**，或直接运行 `bash xops.sh bench`。原来的 CPU 和磁盘测试仍是 `3`、`4`。

| 性能菜单 | 命令（`bash xops.sh …`） | 用途与影响 |
| --- | --- | --- |
| `1` | `info` | 查看系统、架构、CPU、内存、负载、运行时间和磁盘空间，不跑分 |
| `2` | `gb` | 进入 Geekbench 系列菜单，选择单核 / 多核跑分版本 |
| `3` | `cpu` | `openssl speed` 单线程 SHA-256 快测，约 3 秒，不代表综合 CPU 性能 |
| `4` | `disk [目录]` | 默认在当前目录临时顺序写入、读取 256 MiB，要求至少 512 MiB 剩余空间，结束后自动清理 |
| `5` | `nq` | [NodeQuality](https://github.com/LloydAsp/NodeQuality) 节点综合测试：硬件、IP、网络、回程路由等 |
| `6` | `tq` | [TcpQuality](https://github.com/ibsgss/TcpQuality) 网络测试：TCP 延迟、重传、吞吐等 |

磁盘测试使用 Direct I/O，不清空系统缓存、不写裸盘。不支持直接读写的文件系统会报错。零填充、云盘缓存、压缩和突发额度都可能影响结果。生产环境请避开高峰期。

### GB 系列

从主菜单选择 **`2 → 2`**，再按下表选择一个版本。也可以直接运行，例如 `bash xops.sh gb7`。比较两台机器时，请使用同一代 Geekbench。

| GB 菜单 | 命令 | 版本 | `/tmp` 最少可用空间 |
| --- | --- | --- | --- |
| `1` | `gb5` | Geekbench 5.5.1 | 384 MiB |
| `2` | `gb6` | Geekbench 6.7.3 | 768 MiB |
| `3` | `gb7` | Geekbench 7.1.2（Linux 版要求至少 4 GB 内存） | 1536 MiB |

- 支持 x86_64 和 ARM64 预览版。需要 `curl`、`tar`、`sha256sum` 和可执行的 `/tmp`；以 root 启动时通过 `runuser` 降权为 `nobody`。从官方 CDN 下载对应安装包，核对脚本中固定的 SHA-256 后才解压。下载来源：[当前版本](https://www.geekbench.com/download/) · [旧版](https://www.geekbench.com/legacy/) · [ARM 预览版](https://www.geekbench.com/preview/)。
- **试用版会上传机器信息和成绩，结果可能公开**。确认后 CPU 将高负载运行数分钟，完成后打开输出中的 Geekbench Browser 链接查看结果。请遵守软件许可及服务商的资源使用规则。

### NQ / TQ 第三方测试

从主菜单选择 **`2 → 5`**（NQ）或 **`2 → 6`**（TQ），也可直接运行 `bash xops.sh nq` 或 `bash xops.sh tq`。核对来源后输入 `Y` 或 `y` 继续，直接回车取消。启动后按第三方工具自己的提示选择测试项目。

- NQ 入口：`https://run.NodeQuality.com`。NQ 会上传报告，可能包含 IP 和硬件信息。
- TQ 入口：`https://tcpquality.ibsgss.uk/run`。TQ 会连接外部测速节点，部分测试可能上传或分享结果。
- 两个入口都需要 **root 权限**（普通用户需要 `sudo`），会继续下载组件，可能产生大量流量。请在信任来源且服务商允许的情况下运行。XOps 只检查入口下载是否成功、脚本头和 Bash 语法，**不锁定第三方脚本版本，也不保证其内容安全**。
- XOps 不将下载流直接交给 Bash，也不递归删除第三方工作目录。若提示有残留，请先检查报告和挂载情况。

## 检查脚本

```bash
bash -n xops.sh
shellcheck -x xops.sh tests/*.sh
bash tests/smoke.sh
```

本地测试只使用临时目录，不修改真实 SSH 服务。GB、NQ、TQ 的下载和运行均使用离线模拟，不执行外部跑分程序、不上传结果。在 Linux 上会运行约 3 秒的 CPU 快测及一次 256 MiB 临时文件读写。GitHub Actions 额外在一次性 Linux 虚拟机中启动仅监听 `127.0.0.1` 的独立 OpenSSH 实例，验证真实密钥登录、策略切换及定时撤回命令。
