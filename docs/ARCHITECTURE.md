# ConnDock 架构

当前目标为 macOS 14 及以上版本的 Apple Silicon Mac。开发范围见[任务书](requirements.md)。

```mermaid
flowchart TD
    Mac[macOS App / SwiftUI] --> Shared[ConnDockKit 共享 Swift 模块]
    Shared --> Preferences[AppPreferences / UserDefaults]
    Shared --> Catalog[String Catalog / zh-Hans & en]
    Shared --> Terminal[按需创建的 SwiftTerm 原生视图]
    Shared --> Files[RemoteFilesModel / 文件与传输队列]
    Shared --> Monitor[ServerMonitorModel / Swift Charts]
    Shared --> Bridge[TerminalSession / UniFFI Swift 对象]
    Shared --> Trust[HostTrustStore / 本机非秘密记录]
    Shared --> Library[HostLibrary / MainActor]
    Library --> Store[版本化 SwiftData / 本机配置]
    Library --> Vault[Keychain actor / 不同步的认证材料]
    Shared --> Backup[本机加密配置导入与导出]
    Backup --> Library
    Bridge --> FFI[ConnDockFFI XCFramework]
    Files --> Disk[TransferDiskFile actor / 本机授权文件]
    Files --> FFI
    Monitor --> FFI
    FFI --> Core[conndock-core / Tokio / russh]
    Core --> SSH[远程 SSH 服务器 / PTY]
    Core --> SFTP[russh-sftp / 独立 Channel]
    Core --> Collector[固定 Linux 只读采集 / 独立 Channel]
    Core --> Events[有界状态和原始输出队列]
    Events --> Bridge
    Bridge --> Terminal
```

## 工作区与存储

- `ConnDockKit` 使用 SwiftUI，通过 `NSViewRepresentable` 嵌入 SwiftTerm。语言、外观和布局由 `AppPreferences` 在本机保存。中英文界面文案集中于 String Catalog。
- `WorkspaceState` 分别管理主机、标签和会话身份。凭据读取和重连完成后复核发起标签与生命周期，防止迟到的结果恢复已关闭的会话。
- `HostLibrary` 使用本地 SwiftData，显式关闭 CloudKit。V2 至 V5 迁移保留主机、分组、标签、连接选项及凭据引用，V5 移除旧同步表。搜索字段按需缓存，重新加载主机库时失效。
- 密码、私钥和口令保存在本机 Keychain。新凭据写入成功后才提交配置，删除失败的旧引用进入重试队列。跨设备迁移使用[加密配置备份](CONFIGURATION-BACKUP.md)。

## SSH 与终端

- Rust 工作区包含 `conndock-core`、`conndock-apple-ffi` 和 `conndock-mcp`。通过 `scripts/build-xcframework.sh` 重建 UniFFI 绑定和 arm64 静态库，生成物不进入 Git。
- SSH 会话共享 Tokio 运行时，分别持有输入队列、尺寸更新和取消信号。首次连接需确认主机指纹，已信任密钥变化时阻断连接。单跳连接分别验证跳板和目标。
- 终端使用 `waitEvents()` 等待事件。Rust 每批最多读取 64 个队列事件，累计输出达到 64 KiB 后停止读取。相邻输出在进入 UniFFI 前合并，状态和认证事件保持原顺序。
- SwiftTerm 按原始字节解析输出，保留 5,000 行滚动历史。隐藏标签和不可见窗口可短暂聚合小块输出。文件与服务模式不请求 PTY。远端转义序列不能自动打开链接或读取剪贴板。

## SFTP 与监控

- `RemoteFilesModel` 每个会话最多保留 50 项任务，同时传输最多两项。Swift 管理本地授权和文件句柄，按块与 Rust 交换数据。Rust 不接收本机文件路径。
- 文件名按 UTF-8 字节区分。大目录在后台排序和建立索引，同目录刷新时复用未变化的结果。文件操作校验会话和目录版本。批量上传合并目录刷新，删除不递归。
- 上传先写远端临时文件，再重命名提交。提交时断网可能导致结果不确定。下载先写私有缓存，同卷优先移动临时文件，跨卷回退到分块复制。自动保存遇到同名文件会另取名称。
- `ServerMonitorModel` 在连接有效、面板可见且应用处于前台时采集 Linux 指标。默认间隔 5 秒，历史最多 120 个采样点。图表按最新采样和时间范围缓存，缺失值不补零。

## MCP 与发行边界

- [MCP](PHASE5-MCP-SETUP.md) 默认关闭。辅助程序负责 stdio 和本机 IPC，主应用负责授权、凭据和远端操作。命令逐次确认，使用独立连接。协议细节见[辅助程序说明](../rust-core/crates/mcp-server/README.md)。
- 正式应用标识为 `com.ruohai.conndock`，Team 为 `86HC8YA388`。Local 保留开发身份。旧应用数据不自动迁移。发行签名、App Group、沙盒和 TestFlight 需要独立验证。
