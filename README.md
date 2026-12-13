# Gokapi · Debian 12+ 文件分享

在个人服务器上运行 [Gokapi](https://github.com/Forceu/Gokapi)。登录后台上传文件，设置有效期、下载次数或密码，将生成的链接发给对方。

原生 systemd 部署，使用独立账户。管理工具 `gk` 仅在调用时运行。支持 Debian 12 及以上、amd64 / arm64 / armhf / riscv64。脚本固定 Gokapi v2.2.4，校验四种架构各自的官方 ZIP SHA-256。

## 一键安装或接入已有安装

以下命令在 **root** 终端执行，无需 sudo。普通用户可先用 `su -` 或 `sudo -i` 切换到 root。最小化系统若缺少 curl，先运行 `apt-get update && apt-get install -y curl ca-certificates`。

**先限制首次配置端口的访问来源**，例如仅允许自己的 IP。初始化页面无需登录。脚本不会修改防火墙，也不会自动配置公网 HTTPS。

```bash
curl -fsSL https://raw.githubusercontent.com/brian952700/gokapi/main/gokapi.sh | bash -s -- install
```

- 第一次打开 `http://服务器IP:53842/setup` 设置管理员和站点地址。终端显示的本机地址可能是内网地址。
- 以后打开 **站点地址 + `/admin`** 上传文件，例如 `https://files.example.com/admin`。分享给别人的是上传后生成的下载链接。
- 使用反向代理时，将站点地址填写为外部 HTTPS 地址。检查代理的请求体大小、超时和转发配置。脚本只验证本机服务。
- 上一版脚本的用户也运行上述命令。匹配旧服务和安装记录后补装 `gk`，保留现有设置。相同版本不自动重启。无法确认归属、服务文件有自定义修改时会停止，请先人工核对。

也可以先下载检查源码。脚本依赖 Bash、systemd 和 Debian 基础工具，按需补装 curl、CA 证书、unzip、iproute2 和 jq。

```bash
curl -fsSLO https://raw.githubusercontent.com/brian952700/gokapi/main/gokapi.sh
less gokapi.sh
bash gokapi.sh install
```

## 首次安装选项

以下示例同时指定首次端口和轻量模式，两项可单独使用。

```bash
curl -fsSL https://raw.githubusercontent.com/brian952700/gokapi/main/gokapi.sh | GOKAPI_PORT=12345 bash -s -- install --light
```

| 上传模式 | 分块大小 | 单文件并行分块 | 单块内存阈值 |
| --- | ---: | ---: | ---: |
| 标准（默认） | 45 MB | 3 | 50 MB |
| 轻量（可选） | 16 MB | 2 | 20 MB |

轻量模式减少并行分块数据量，可能降低吞吐。阈值不限制整个进程的内存。已完成初始化时，程序使用 `/etc/gokapi/config.json` 中的 `Port`、`ServerUrl`、`ChunkSize`、`MaxParallelUploads` 和 `MaxMemory`。脚本不会重写用户配置。需要调整时先备份、停止服务，按 [上游说明](https://github.com/Forceu/Gokapi/blob/v2.2.4/docs/advanced.rst#L479-L535) 修改 JSON，再运行 `gk start`。保留原文件属主和权限。

## 日常管理

直接输入 `gk` 打开中文菜单。非交互终端输出纯文本，可用 `NO_COLOR=1 gk status` 关闭颜色。网页界面由 Gokapi 提供。

| 命令 | 用途 |
| --- | --- |
| `gk status` | 查看服务状态、内存、端口、模式及访问地址 |
| `gk start` / `gk stop` / `gk restart` | 启动、停止或重启 |
| `gk logs` | 跟踪最近的服务日志，Ctrl+C 退出 |
| `gk backup` | 将配置和环境文件备份到 `/var/backups/gokapi/`，仅 root 可读 |
| `gk update` | 获取并执行本仓库 main 上的脚本，按固定版本更新 |
| `gk update --force` | 强制重装并重启，可能打断传输 |
| `gk uninstall` | 删除程序、服务和 gk，保留配置、数据、账户和安装记录 |
| `gk purge --yes` | 不可逆删除本地配置及上传数据，只移除确认由新版创建的账户和组 |

普通卸载后重新运行安装命令可复用配置。若已卸载又要清除数据，请下载脚本后使用 `bash gokapi.sh purge --yes`。外部存储和独立备份不会自动删除。

## 更新与故障恢复

`gk update` 信任本仓库 main 和 HTTPS，下载后检查脚本末尾与 Bash 语法。SHA-256 校验覆盖的是 Gokapi 发布包。需要固定脚本来源时，先审阅特定提交的脚本，再用 `bash gokapi.sh update`。上游发布新版后，仓库需要同步版本号和各架构摘要。

同版本服务停止时用 `gk start`。无响应时先查看 `gk logs` 和 `gk status`，检查端口和监听配置。仅在需要修复时强制重装。安装、启停、备份和卸载有互斥锁。

**跨版本升级前须完整备份**。除 `gk backup` 外，请对上传数据、数据库和外部存储做一致性备份，必要时停服。确认后执行 `GOKAPI_BACKUP_CONFIRMED=1 gk update`。配置备份包含敏感信息，请妥善保管。

启动失败时脚本尝试还原旧程序、管理命令、服务、环境和版本记录。跨版本启动后可能已迁移数据库，此时会保持停服并禁用自动启动。请核验或恢复数据后手动执行 `systemctl enable --now gokapi`。脚本无法自动还原数据库或上传文件。

| 用途 | 路径 |
| --- | --- |
| 程序和管理命令 | `/usr/local/bin/gokapi`、`/usr/local/sbin/gk` |
| 服务和环境 | `/etc/systemd/system/gokapi.service`、`/etc/default/gokapi` |
| 站点配置 | `/etc/gokapi/` |
| 本地数据 | `/var/lib/gokapi/` |
| 安装记录 | `/var/lib/gokapi-installer/` |

## 测试与许可

GitHub Actions 执行 Bash 语法检查、ShellCheck，以及 Debian 12 和 13 的 systemd 容器测试。测试使用临时数据并会执行完全卸载，请勿在个人服务器上直接运行测试脚本。

本仓库安装脚本采用 MIT 许可证。Gokapi 本体遵循其上游许可证。
