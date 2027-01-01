# 终端坞 (ConnDock)

[English](README.en.md) · [下载 macOS 预发行版](https://github.com/niceyu123/ConnDock/releases)

终端坞（ConnDock）是面向 macOS 的原生 SSH 客户端，集成多标签终端、SFTP 文件管理、Linux 资源监控和 SSH Config 导入，支持简体中文与英文。

## 下载

在 [GitHub Releases](https://github.com/niceyu123/ConnDock/releases) 获取 macOS ZIP。预发行包支持 **Apple 芯片 Mac（arm64）**，最低 macOS 14。它采用本地签名，尚未经过 Apple 公证。

## 界面截图

![ConnDock macOS 主工作区（深色模式）](docs/readme-images/macos.png)

开发规格见 [任务书](docs/requirements.md)。

## JumpServer 资产与监控

1. 保存一个 JumpServer 网关，用户名填堡垒机登录名，目标资产留空。展开左侧网关箭头即可通过 SSH 读取授权资产。未保存密码时可在侧栏临时输入，首次连接请核对指纹。
2. 单击服务器即可进入。重复单击会切回已有会话。“直连并加载 SFTP”也会优先复用匹配的会话和已打开的目录。右键选择新建标签可打开独立终端。相同已保存网关、资产和账号可复用仍在线的 SSH 连接和 SFTP 浏览通道。关闭单个标签不会关闭其他标签，底层网络中断会影响共用连接的标签。交互认证和额外跳板保持独立连接。设置 → 通用 → 会话工具中可以改回双击连接，或关闭展开时自动刷新。
3. SSH 发现适用于提供直连快捷键的 KoKo 中英文全屏资产表。已填写的登录用户名优先使用。留空时，单击资产会读取账号选项，有多个用户名时先选择。若堡垒机直接进入 Linux 终端，ConnDock 会在独立会话里用 `id -un`、`hostname -f` 和 `hostname -I` 核对用户名与目标，再建立直连。默认记住成功登录的用户名，下次启动可直接复用，也可右键忘记。
4. 资产直连成功后默认自动连接 SFTP 并读取目录，底部文件区保持原折叠状态。可在“设置 → 通用 → 会话工具 → JumpServer 文件加载”中切换为按需加载。右上角的右栏按钮显示当前服务器监控，波形按钮打开右侧监控总览。按需启动采集。点击总览的放大按钮可在独立标签查看趋势或批量操作。
5. 首次通过 SSH 读取成功后，资产列表和分组折叠状态默认保存在本机。重启后可直接单击资产，无需刷新。网关密码仍按原有钥匙串设置读取，未保存时需要重新输入。前台展开的网关默认每 30 分钟尝试静默更新，遇到交互认证请手动刷新。更新失败保留上次列表，完整列表中已消失的资产会标记为不可用。
6. “设置 → 通用 → 会话工具”可分别控制资产列表和已验证用户名的保存，调整自动刷新间隔，或清除所有网关的 SSH 资产缓存。清除不会删除手动保存的资产、别名、备注、收藏和置顶。
7. 连接时可从资产行查看当前进度。右键终端标签打开“连接详情”，可分别查看用户名识别、SSH 建连、认证、首次输出、提示符和文件加载耗时。认证耗时已计入 SSH 建连时间，直连至提示符的总耗时不包含此前的用户名识别。
8. 遇到不兼容的菜单、地址无法核对或远端限制命令时，可以右键编辑资产填写登录用户名。也可在“设置 → 通用 → 会话工具”关闭自动识别，继续通过 JumpServer 菜单使用终端。仅菜单连接不会在网关上启用资产监控或文件服务。

## 环境与版本

| 项目 | 固定版本 / 最低要求 |
|---|---|
| 最低系统 | macOS 14 |
| 本次开发工具 | Xcode 27.1、Swift 6.4（Swift 6 模式） |
| 工程生成 | XcodeGen 2.46.0 |
| Rust | 1.99.1，`rust-core/rust-toolchain.toml` |
| UniFFI | 0.32.2，proc macros + library mode |
| Tokio | 1.48.0，网络、时间、同步与两个后台运行时线程 |
| russh | 0.65.0，ring 后端，固定版本 |
| russh-sftp | 3.0.1，固定版本，独立 SFTP Channel |
| SwiftTerm | 1.19.0，固定稳定 1.x API，原生 AppKit 包装 |

Rust 依赖由 `Cargo.lock` 锁定；Swift 依赖由 Xcode 工程中的 `Package.resolved` 锁定。rmcp 固定为 3.8.0，随 macOS helper 构建。SwiftData 保存本机主机、分组和标签。Keychain 按用户选择保存认证材料。

macOS **仅支持 Apple Silicon（M 系列，arm64）**，正式放弃 Intel，不发布 Universal Mac 包。XCFramework 仅提供一个 macOS arm64 slice。Xcode、Rust 构建和验证脚本均排除 x86_64，统一验证会检查实际 App Mach-O 与 XCFramework 架构。

## 首次构建

需要完整 Xcode、Rustup 与 XcodeGen。Rustup 安装后脚本会自动将 `$HOME/.cargo/bin` 加入当前进程 PATH，不修改 shell 配置。

```bash
brew install xcodegen
xcodebuild -downloadComponent MetalToolchain  # SwiftTerm 的 Metal 着色器需要此官方组件
# 如未安装 Rust，请通过 https://rustup.rs 的官方安装步骤安装。
./scripts/build-xcframework.sh
xcodegen generate --spec apple/project.yml
open apple/ConnDock.xcodeproj
```

Xcode 选择 `ConnDock-macOS` Scheme。Debug/Release 配置面向已配置 Apple Developer 团队和应用标识的开发环境。`Local` 配置保留原 `local.SSHClient.macOS`、ad-hoc 签名；测试脚本显式选择 Local。macOS 保留 App Sandbox、出站与用户选择文件读写；为默认关闭的 MCP Unix socket 增加 network.server，未启用时不监听，不提供 HTTP。正式 helper 与主 App 使用独立 macOS App Group；Local helper 为 ad-hoc 诊断形态，不能代替正式沙盒验收。

SwiftTerm 1.19.0 包含生成自身 Git 版本信息的 build-tool plugin。已核查固定版本的插件和生成器，仅读取包内 Git 信息、写入派生 Swift 文件。Xcode 首次打开时可显示插件信任提示；本地脚本通过本次命令的 `-skipPackagePluginValidation` 运行已核查插件，不修改全局信任设置。升级依赖时必须重新检查。

## 使用与范围

- 默认简体中文、跟随系统外观；设置可立即切换 English、浅色/深色。语言、外观、终端配色分别保存在当前设备 UserDefaults。
- 终端默认使用系统等宽字体，可在设置中选择其他可用字体和配色方案，字号可在 10–24 之间调整；字号变化立即更新当前终端和 PTY 尺寸，独立保存到本机。
- 界面支持跟随系统、浅色与深色三种外观。工作区和默认终端采用 JetBrains 风格的配色，深色使用石墨灰，浅色使用白色编辑区和浅灰工具区。蓝色和青绿强调色可选，终端也可单独选择其他配色。
- 普通 SSH 会话默认收起监控和文件面板，文件与服务模式默认展开文件面板。已保存的面板偏好优先。可在“设置 → 外观”选择常驻命令输入栏，或用底部输入按钮临时展开。
- macOS 主工作区包含可折叠的主机侧栏（搜索、分组、收藏、最近连接、标签与右键操作）、多标签/分屏 SSH 终端、右侧服务器监控面板和底部 SFTP/传输/命令/端口转发面板；“布局”菜单可显隐或恢复，分隔线可拖动调整，布局保存到本机。
- “新建连接”支持密码和通过文件选择器导入 OpenSSH Ed25519 私钥（可含口令）。可只保存非秘密配置，也可保存后连接；新建连接默认勾选“记住凭据”，凭据保存在本机钥匙串。取消勾选时，本次输入的凭据仅用于本次连接。
- “设置 → 通用 → 配置备份”支持通过加密文件导入、导出主机、分组、标签、连接选项及已保存的密码/私钥/私钥口令；独立备份密码至少 12 个字符。导入先解密预览再确认，重复主机保留本机配置，凭据仅写入本机 Keychain；详细范围与合并规则见 [加密配置备份](docs/CONFIGURATION-BACKUP.md)。
- 连接表单的“文件与服务模式”只建立认证后的 SSH transport，不请求 PTY 或 shell，供 SFTP 和服务器支持的服务/监控使用；受限账号是否允许 SFTP、exec 仍由服务器决定。
- 跳板机选择一台已保存的直连主机，两端分别验证主机指纹并认证。暂不支持多跳；缺失跳板机、凭据或目标信任时明确失败，不降级直连。未保存连接重新打开时保留路由和模式。
- 交互式认证支持 keyboard-interactive，以及密码/密钥被服务器部分接受后继续验证 MFA。逐轮显示确切账号、地址和服务器原始提示；答案只用于当前请求，不保存。关闭或取消会取消未完成认证。
- macOS Agent 只使用明确填写的 SHA256 公钥指纹，不遍历尝试其他密钥，也不做 Agent forwarding。优先选择“使用应用容器内专用 Agent”，在本机终端手动执行表单给出的 `ssh-agent -a ...`、`SSH_AUTH_SOCK=... ssh-add` 命令，并用同一 socket 的 `ssh-add -l` 获取指纹。应用不执行这些配置命令、不读取私钥。socket 与目录书签只在本机保存；容器外系统 Agent 可能被 App Sandbox 拒绝，选择目录不保证开放 socket 网络权限，遇到此限制会明确报错。
- 已保存主机可编辑、分组、收藏、删除或测试连接。点击当前已连接主机选中其标签；悬停或右键“在新标签中连接”可建立独立会话。删除配置不强制中断正在使用的终端。
- 首次连接必须明确确认 SHA256 主机指纹；已信任密钥变化将阻止连接。取消连接、关闭标签都会结束后台任务。重连可使用保存的 Keychain 引用；未保存、丢失或不可访问时要求重新输入。修改地址、端口、账号或认证方式不会静默沿用旧凭据。
- SFTP 支持目录导航、路径收藏、文件名筛选、列排序、可选跟随终端目录（OSC 7）、新建目录、重命名、删除空目录或文件、拖拽上传与下载；文件名按原始值处理。传输使用最大 256 KiB 数据块（不支持 `limits@openssh.com` 的服务端回退 64 KiB）和远端临时文件，展示实时速率与预计剩余时间，覆盖须明确确认。默认下载到本机下载目录，可在设置中指定其他目录。并发下载遇到同名文件时自动改名。传输支持取消和重试。
- Linux 监控使用独立只读 SSH Channel 和 Swift Charts 实时趋势图，可查看 CPU、内存、分区、网卡、运行时间及采集耗时。默认刷新间隔为 5 秒，可选 2、5、10 或 30 秒。隐藏监控或离开前台自动停止采集，非 Linux 明确提示不支持。
- 底部输入栏仅在当前会话内存中保留最近 100 条已提交的单行命令，重复命令移到最前。按 ↑ / ↓ 翻阅，或点击时钟图标搜索、回填和清空历史。回填不自动执行，断开后清空历史。直接在终端键入的内容不收录。可主动将草稿保存到本机钥匙串。在生产环境主机上通过底部命令栏、常用命令面板或 SFTP 菜单发送命令时需要确认，直接在终端键入仍按原方式发送。
- 主机支持逗号分隔标签、去重、列表展示和搜索。跨设备迁移使用加密配置文件。
- 关于页显示实际 App 版本/build 与构建类型；Rust bridge 版本单独通过 UniFFI 从已链接库返回。
- macOS 快捷键：`⌘N` 新建连接、`⌘K` 查找服务器、`⌘P` 快速连接、`⇧⌘T` 搜索标签、`⌘T` 新终端、`⌘W` 关闭标签、`⌘F` 终端内查找、`⌘D`/`⇧⌘D` 左右/上下分屏、`⌘1`–`⌘9` 与 `⇧⌘[`/`⇧⌘]` 切换标签、`⌘=`/`⌘-`/`⌘0` 缩放终端字号、`⌘B`/`⌘I`/`⌘J` 显隐侧栏/监控栏/底栏、`⇧⌘J` 显隐当前会话的命令输入栏、`⌘,` 设置。

## 应用图标

图标母版及生成方式见 [图标说明](apple/Artwork/README.md)。应用内单色图标随深浅色外观调整。

尺寸资源已纳入源码；修改平台母版后，可使用 macOS 自带工具重建，无需新增依赖：

```bash
./scripts/generate-app-icons.sh
xcodegen generate --spec apple/project.yml
```

## 验证

```bash
./scripts/verify.sh        # Cargo fmt/clippy/test、翻译检查、macOS arm64 slice、App 架构检查及构建/测试
./scripts/verify.sh --ui   # 额外运行 macOS UI 自动化及截图附件
./scripts/test-stability.sh # 隔离 Linux 4 连接 90 秒 + macOS 会话恢复与重复关闭标签
./scripts/test-phase6-ui.sh # macOS 隐私、版本与设置界面
python3 scripts/check-release.py --source-only # 隐私资源、图标与本地导出约定
./scripts/archive-release.sh macos --unsigned # 仅 Release 编译归档，不能分发
./scripts/test-local-ssh.sh  # 本机临时真实 OpenSSH + Rust 集成测试
./scripts/test-local-ssh.sh --apple  # 额外运行macOS Rust/UniFFI/SwiftTerm 链路
./scripts/test-local-ssh.sh --connections # Phase 8 无 PTY、跳板、MFA 和 Agent 的隔离真实 SSH
CONNDOCK_CONNECTIONS_APPLE=1 ./scripts/test-local-ssh.sh --connections # 额外验证macOS transport/SFTP/跳板的 UniFFI 链路
CONNDOCK_TEST_PHASE=phase2 \
CONNDOCK_TEST_METHOD=testSavedHostsUseKeychainAndSwitchLiveSessions \
./scripts/test-local-ssh.sh --apple  # 真实 Keychain、磁盘重开、多会话切换
CONNDOCK_TEST_PHASE=phase2 \
CONNDOCK_TEST_PLATFORM=macos \
CONNDOCK_TEST_METHOD=testRealSSHConnectionFormAndScreenshots \
./scripts/test-local-ssh.sh --apple-only  # macOS 表单、指纹确认、真实键盘输入与浅深截图
```

日志和 `.xcresult` 在 `build/`。公开展示图存放在 `docs/readme-images/`。UI 自动化使用独立偏好域和独立 SwiftData 路径，不修改实际主机库。macOS 鼠标自动化运行时请保持桌面空闲。

macOS 的默认派生目录在系统临时目录中，可用 `MAC_BUILD_DIR` 覆盖。Apple 构建/测试脚本互斥运行，避免同一 App 被并发安装或替换。

```bash
./scripts/export-screenshots.swift build/macOS-ui-<时间戳>.xcresult
```

## 目录

```text
docs/requirements.md              # 唯一有效任务书
docs/ARCHITECTURE.md              # 架构、职责和边界
docs/CONFIGURATION-BACKUP.md      # 加密配置备份说明
docs/PHASE5-MCP-SETUP.md          # macOS MCP 接入配置指南
docs/ui/macos-dark.png            # 设计参考
apple/project.yml                 # 可重复生成工程的配置
apple/ConnDock.xcodeproj          # 已生成工程与共享 Schemes
apple/Apps/macOS/                 # 当前 App 入口
apple/Shared/                     # 设备偏好、主题、布局和工作区模型
apple/Features/                   # Hosts/Terminal/SFTP/Monitoring/Tunnels/Settings/AIIntegration
apple/Resources/Localizable.xcstrings
apple/Packages/SSHCoreBridge/     # 生成的 UniFFI Swift + XCFramework
apple/{Tests,UITests}/
rust-core/crates/{ssh-core,apple-ffi,mcp-server}/
scripts/                          # 构建、绑定生成和验证
```

- **MCP 集成**：使用方法与权限边界见 [MCP 配置](docs/PHASE5-MCP-SETUP.md)。隔离真实链路运行 `scripts/test-mcp.sh`；加 `--codex` 验证本机 Codex CLI，使用临时参数，不改全局客户端配置。MCP 默认关闭，请求仅访问用户明确授权的主机 UUID，凭据留在主 App 的 Keychain 中。
- **终端分屏与 SSH Config 导入**：macOS 支持布局菜单、`⌘D`/`⇧⌘D` 或标签右键分屏，两窗格输入独立，SFTP/监控/命令跟随当前窗格。主机侧栏加号菜单支持选择 OpenSSH Config 预览并勾选导入。
- **隐私说明**：可在「设置 → 安全」查看本机存储、连接与授权范围。

## 2026-10-28 内部命名统一

工程 Target/Scheme 使用 `ConnDock-macOS`，Swift 模块和可执行文件为 `ConnDock`，共享包为 `ConnDockKit`，UniFFI 模块为 `ConnDockFFI`，Rust 包使用 `conndock-` 前缀，MCP helper 为 `conndock-mcp`。使用新的 Scheme 重新构建；已有外部 MCP 配置需按设置页展示的新 helper 路径更新。

为保持已有数据可访问，Local Bundle ID `local.SSHClient.*`、本地 `SSHClient` 数据目录、Keychain 服务名继续保留。这些是持久化兼容标识。正式 Bundle ID 继续使用 ConnDock 身份。UniFFI 生成物通过脚本重建。
