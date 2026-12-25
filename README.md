# Hysteria2 服务端一键安装与管理脚本

基于 [Hysteria2 官方文档](https://hysteria.network/docs/) 重写的一键部署脚本，支持官方源下载内核、ACME / 自签名证书、原生端口跳跃、systemd 托管与在线自更新。

## 一键安装

在 Linux 服务器上以 root 执行：

```bash
wget -O /root/install.sh https://raw.githubusercontent.com/huakai569121/hy2-installer/main/install.sh && bash /root/install.sh
```

安装过程中会自动创建 `hy2` 快捷命令，之后在终端输入 `hy2` 即可打开管理菜单。

## 功能菜单

| 编号 | 功能 |
|---|---|
| 1 | 安装 / 重装 Hysteria2 |
| 2 | 卸载（服务、二进制、配置、快捷命令） |
| 3 | 查看配置与节点信息 |
| 4 | 退出 |
| 5 | 在线更新内核（下载校验、原子替换、失败自动回滚） |
| 6 | 服务管理（启动 / 停止 / 重启 / 状态） |
| 7 | 更新管理脚本（从本仓库拉取最新版） |

后续更新管理脚本：终端运行 `hy2`，选择 `7`；或重新执行一键安装命令。

## 主要特性

- **官方源**：版本查询 `api.hy2.io/v1/update`，内核主源 `download.hysteria.network`，失败回退 `github.com/apernet/hysteria/releases`；下载后校验 `version` 再替换。
- **证书二选一**：
  - ACME 自动证书：HTTP-01（需放行 80 端口）或 Cloudflare DNS-01（Token 需 `Zone:Read`、`Zone.DNS:Write` 权限）。
  - 自签名证书：ECDSA P-256，私钥权限 `600`，客户端自动设置 `insecure=1`。
- **原生端口跳跃**：使用服务端 `listen: :起始端口-结束端口`，由 Hysteria2 内核自动设置并清理防火墙规则，无需手工写死网卡名。
- **配置安全**：一次性生成完整 YAML，认证密码默认随机生成，分享链接按官方 URI 规范做百分号编码。
- **systemd 托管**：唯一启动入口，避免多实例抢占端口；服务异常自动重启。

## 产物路径

| 文件 | 说明 |
|---|---|
| `/root/hy3/config.yaml` | 服务端配置（权限 600） |
| `/root/hy3/neko.txt` | `hysteria2://` 分享链接 |
| `/root/hy3/clash-mate.yaml` | Mihomo / Clash.Meta 节点配置片段 |
| `/usr/local/bin/hy2` | 管理菜单快捷命令 |

## 修改上游地址

如果 fork 本仓库，只需修改 `install.sh` 顶部的 `REPO_RAW_URL` 一行，指向你自己的 raw 地址，菜单 `7` 就会从你的仓库拉取更新。

## 致谢与许可证

- 交互形态参考自 [seagullz4/hysteria2](https://github.com/seagullz4/hysteria2)，核心代码按官方文档独立重写。
- 协议实现：[apernet/hysteria](https://github.com/apernet/hysteria)。
- 本项目采用 [GPL-2.0](LICENSE) 许可证。
