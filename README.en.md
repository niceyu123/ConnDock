# ConnDock

[简体中文](README.md) · [Download macOS preview](https://github.com/niceyu123/ConnDock/releases)

ConnDock is a native SSH client for macOS. It brings SSH terminals, SFTP transfers, and Linux resource monitoring into one workspace.

## Download

Get the macOS ZIP from [GitHub Releases](https://github.com/niceyu123/ConnDock/releases). The preview requires an **Apple silicon Mac (arm64)** running macOS 14 or later. It is locally signed and has not been notarized by Apple.

## Screenshots

![ConnDock macOS workspace in dark mode](docs/readme-images/macos.png)

## Features

- Organize saved hosts with groups, tags, favorites, recent connections, and OpenSSH Config import.
- Use multiple SSH terminal tabs and split panes, search the current pane's scrollback, and choose terminal fonts and themes.
- Connect using passwords or supported OpenSSH keys. Single-hop jump hosts and keyboard-interactive authentication support common MFA flows.
- Expand a JumpServer gateway to discover SSH assets. The local list and verified login usernames are restored at launch so you can click an asset without refreshing first. Adjust the 30-minute refresh interval or clear the cache in Settings → General → Session Tools.
- New tabs for the same saved JumpServer gateway, asset and account can reuse a live SSH connection and SFTP browser channel. Each terminal has its own shell. A transport failure affects all tabs using it. Interactive authentication and additional jumps keep separate connections.
- Browse and transfer files with SFTP. File and Services mode opens an authenticated connection without requesting a terminal.
- View CPU, memory, disk, and network metrics on supported Linux hosts.
- Export and import encrypted configuration backups to move settings between devices. SSH credentials you choose to save are stored in the device Keychain. See the [backup guide](docs/CONFIGURATION-BACKUP.md).
- Switch between Simplified Chinese and English and choose system, light, or dark appearance.

## Build from source

Requirements include macOS 14 or later on Apple silicon, full Xcode with Swift 6, Rustup, and XcodeGen.

```sh
brew install xcodegen
xcodebuild -downloadComponent MetalToolchain
./scripts/build-xcframework.sh
xcodegen generate --spec apple/project.yml
open apple/ConnDock.xcodeproj
```

Select the `ConnDock-macOS` scheme and use the `Local` configuration for local development.

ConnDock uses SwiftUI and SwiftTerm for the native interface, Rust and russh for SSH, and UniFFI for the bridge. See the [architecture](docs/ARCHITECTURE.md) and [Chinese README](README.md) for detailed configuration and verification commands.
