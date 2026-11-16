<p align="center">
  <img src="docs/github-assets/app-icon.png" width="96" alt="AppProxy 图标" />
</p>

# AppProxy

**面向 ChatGPT 的轻量级 macOS 原生代理工具。**

AppProxy 基于 SwiftUI 与 Mihomo，通过专用启动让 ChatGPT 单独使用订阅节点，其他应用及其访问的网站沿用原有网络设置。导入订阅、选择节点、点击“开启代理”，即可启动已安装的 ChatGPT，继续使用原有账户与本地数据。

**本程序由 AI 制作完成，不保证稳定性。**

## 界面预览

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/github-assets/overview-dark.png" />
  <img src="docs/github-assets/overview-light.png" width="600" alt="AppProxy 首次配置时的概览界面，包含代理开关、运行状态和空节点列表" />
</picture>

## 主要功能

- **专用启动**，为 ChatGPT 配置独立的本机代理入口。
- **订阅管理**，支持 HTTPS 订阅、本地 Mihomo YAML 与定时更新。
- **节点管理**，支持节点选择、代理组切换和延迟测试。
- **原生界面**，支持菜单栏、Dock 和系统浅色、深色外观。
- **连接日志**，查看连接、命中规则及实际出站链。
- **会话守护**，退出界面后维持正在使用的代理入口，随 ChatGPT 退出清理。

## 安装与使用

需要 **macOS 14 或更高版本、Apple Silicon Mac**。

1. 在 [Releases](https://github.com/mushanghan/AppProxy/releases/latest) 下载 Apple Silicon 版 DMG。
2. 将 `AppProxy.app` 拖到 `Applications` 并打开。
3. 在“订阅与节点”中导入自己的订阅或 YAML，选择节点。
4. 完全退出 ChatGPT，再点击 AppProxy 的“开启代理”。

首次使用需自行添加节点。关闭代理或替换运行配置前，请先退出正在使用该入口的 ChatGPT。切换节点后，新连接使用所选节点。

当前发布包采用本地开发签名，Developer ID 签名与 Apple 公证尚待完成。其他 Mac 的 Gatekeeper 可能拦截打开。

## 当前适配范围

- 专用启动当前适配 `ChatGPT.app`，其他应用仍需逐项验证。
- 支持主界面的 HTTP、HTTPS 和 WebSocket。子进程取决于其是否采用代理环境变量，普通 UDP、QUIC 和共享网络进程存在覆盖限制。
- DNS 使用系统解析环境，IPv6 目标的可达性取决于客户端、节点和网络条件。
- 订阅需包含内联 `proxies`，支持 `select`、`url-test`、`fallback` 代理组。

## 数据与安全

订阅与节点配置加密保存，密钥由 macOS 钥匙串管理。订阅更新保留用户的应用管理配置。

运行配置包含连接凭据，保存在 `0700` 私有目录内，文件权限为 `0600`。Controller 仅绑定本机回环地址并启用认证，各进程以普通用户身份运行。

## 从源码构建

需要 Swift 6，以及包含 Icon Composer、`actool` 的 Xcode。已在 Xcode 27.2 验证。

```sh
python3 scripts/fetch-core.py
swift build -c release
swift test
```

内核从 Mihomo 官方发布下载并校验 SHA-256。

构建 DMG 安装包。

```sh
python3 scripts/package-dmg.py
```

输出位于 `dist/`，图标源文件为 `Resources/AppIcon.icon`。

## 问题反馈

欢迎提交 Issues，请附系统与应用版本、复现步骤及脱敏后的日志。

## 开源许可

AppProxy 与 Mihomo 采用 GPL-3.0，Yams 与 LibYAML 采用 MIT 许可证。详见 [LICENSE](LICENSE) 和 [第三方软件说明](THIRD_PARTY_NOTICES.md)。

感谢 Mihomo、Yams 与 LibYAML 项目的开发者和维护者。[Mihomo](https://github.com/MetaCubeX/mihomo) · [Yams](https://github.com/jpsim/Yams) · [LibYAML](https://github.com/yaml/libyaml)
