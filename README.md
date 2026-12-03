# XWarp 公开稳定版

一条命令进入安装向导，不需要 GitHub 账号、Token、手动克隆仓库或 Docker 登录。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/howellxuKing/xwarp-install/main/install_script.sh)
```

在 Debian/Ubuntu x86_64 服务器的 root 终端运行。首次需要访问 GitHub、GHCR 和系统软件源；建议至少 1 GB 内存，安装前保留数据备份。

## 安装与使用

- 新服务器按菜单 **2 后端 → 3 核心 → 1 前端** 安装，完成一个组件后可继续选择下一个。
- 前端端口留空，由脚本自动从 **49152～65535** 选择空闲端口，安装后保持不变。
- HTTPS 独立订阅和简洁入口使用菜单 **26**；填写域名及对应证书文件，面板端口留空、入口模式选 **1**，自动生成高位随机端口。订阅默认使用 443。
- 已有 Caddy 只把 80 端口跳转到面板端口时，用菜单 **33** 就地增加 443 上的注册和订阅，不重装、不改面板端口。只有 443 已经应答公开接口之后，脚本才把 `config/gateway.json` 里的 `subscription_base` 写成 `https://域名`（不带端口、不带路径），`subscription_port` 写成 `443`。这个入口需要包含 [xwarp#6](https://github.com/howellxuKing/xwarp/pull/6) 的后端镜像；`release.json` 里的固定摘要还没有这个功能，升级镜像前不要指望 443 上的订阅已经可用。
- 安装后红色醒目区域显示完整登录地址。新安装显示初始管理员账号和随机密码；已有账号密码不会重置。请保存显示的地址和密码。
- 云防火墙启用时，放行最终显示的面板 TCP 端口，以及实际节点需要的 TCP/UDP 端口。
- 使用现有安装时，先备份再进入维护；菜单 **8/9** 分别升级前端/后端，菜单 **19** 修改面板端口，菜单 **22** 重置管理员密码。
- 备份可能短暂停止节点；SSH 如果经由这些节点也可能断开。后台维护任务会继续，重连后检查任务日志，不要重复执行。
- 同步公开版代码或升级不需要重置服务器。重装系统会删除原有数据，需另行备份。

## 发布与开发

默认后端 API 仅监听本机，适合前后端安装在同一台服务器。已有版本升级时会保留当前 API 监听地址；无法确认时会在停止服务之前拒绝升级。

高级分布式部署可在安装后端前指定 `XWARP_API_BIND` 为服务器的内网地址，并通过 `XWARP_TRUSTED_PROXIES` 指定前端代理 IP；务必用云防火墙限制 API 来源。普通同机安装不需要设置这些变量。

后端：[xwarp](https://github.com/howellxuKing/xwarp)；前端：[xwarp-ui](https://github.com/howellxuKing/xwarp-ui)。安装使用 `release.json` 固定镜像摘要，公开镜像支持匿名拉取。

后续开发继续在私有开发副本进行，检查通过后再同步此稳定版。公开仓库不包含真实服务器密码、入口密钥、数据库备份或证书私钥。

本项目基于 [Trojan Panel 安装脚本](https://github.com/trojanpanel/install-script) 修改，保留原项目许可和致谢；历史文档保存在 `README_ARCHIVE*.md` 及 `archive/`，不适合作为当前安装指引。
