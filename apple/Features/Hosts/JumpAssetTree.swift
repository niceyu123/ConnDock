#if os(macOS)
  import SwiftUI

  struct JumpAssetSection: Identifiable {
    let id: String
    let depth: Int
    var name = ""
    var count = 0
    var asset: JumpAsset?
    static func paths(_ group: String) -> [String] {
      var current = ""
      return group.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
        !$0.isEmpty
      }.prefix(12).map {
        current = current.isEmpty ? $0 : current + "/" + $0
        return current
      }
    }
    static func build(_ items: [JumpAsset], collapsed: Set<String>) -> [Self] {
      var children = [String: [String]]()
      var counts = [String: Int]()
      var rows = [String: [JumpAsset]]()
      var result = [Self]()
      for asset in items {
        if asset.pinned == true {
          result.append(Self(id: "asset." + asset.rowID, depth: 0, asset: asset))
          continue
        }
        var parent = ""
        for key in paths(asset.group) {
          if counts[key] == nil { children[parent, default: []].append(key) }
          counts[key, default: 0] += 1
          parent = key
        }
        rows[parent, default: []].append(asset)
      }
      func append(_ parent: String, _ depth: Int) {
        for key in children[parent] ?? [] {
          result.append(Self(id: "node." + key, depth: depth, name: key, count: counts[key] ?? 0))
          if !collapsed.contains(key) { append(key, depth + 1) }
        }
        for item in rows[parent] ?? [] {
          result.append(Self(id: "asset." + item.rowID, depth: depth, asset: item))
        }
      }
      append("", 0)
      return result
    }
  }

  struct JumpAssetTree: View {
    @Environment(WorkspaceState.self) private var workspace
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette
    let host: StoredHost
    let items: [JumpAsset]
    @State private var temporaryFolds = Set<String>()
    @State private var menuPassword = ""

    var body: some View {
      let recent = workspace.lastAsset(for: host)
      let searching =
        !workspace.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || workspace.hostFilter != .all
      let folds =
        searching ? temporaryFolds : workspace.library?.jumpDirectory.collapsed(for: host.id) ?? []
      let visible =
        workspace.hostFilter == .connected
        ? items.filter { workspace.assetConnected($0, host: host) } : items
      let nodes = JumpAssetSection.build(visible, collapsed: folds)
      LazyVStack(alignment: .leading, spacing: 1) {
        if workspace.library?.connectionOptions(for: host.id).filesOnly == false && !searching {
          let loading = workspace.menuRequests[host.id] != nil
          Button {
            if loading { workspace.cancelMenu(host.id) } else { workspace.refreshMenu(for: host) }
          } label: {
            HStack(spacing: 6) {
              if loading {
                ProgressView().controlSize(.mini).frame(width: 14)
              } else {
                Image(systemName: "arrow.clockwise").frame(width: 14)
              }
              Copy(
                workspace.discoveringLogin == host.id
                  ? "jms.discoveringLogin" : loading ? "jms.menuLoading" : "jms.menuRefresh"
              ).lineLimit(1)
              Spacer()
              if loading {
                Image(systemName: "xmark.circle")
              } else if let updated = workspace.library?.jumpDirectory.lastRefresh(for: host) {
                Text(updated.formatted(.relative(presentation: .numeric))).lineLimit(1).font(
                  .caption2
                ).foregroundStyle(
                  .secondary)
              }
            }.font(.caption).padding(.horizontal, 6).frame(minHeight: 26).contentShape(Rectangle())
          }.buttonStyle(SidebarButtonStyle()).foregroundStyle(.secondary)
            .accessibilityIdentifier("jms.menuRefresh")
            .help(preferences.text(loading ? "action.cancel" : "jms.menuRefresh"))
          if workspace.library?.jumpDirectory.cacheErrors.contains(host.id) == true {
            Copy("jms.cacheError").font(.caption).foregroundStyle(.orange).padding(.horizontal, 6)
          }
          if let message = workspace.menuErrors[host.id] {
            if message == "jms.menuCredential", host.authMethod == .password {
              HStack(spacing: 4) {
                SecureField(preferences.text("host.password"), text: $menuPassword)
                  .onSubmit { submitPassword() }
                IconButton(key: "jms.menuRefresh", symbol: "arrow.right.circle", macSize: 22) {
                  submitPassword()
                }.disabled(menuPassword.isEmpty)
              }.controlSize(.small).padding(.horizontal, 6)
                .onDisappear { menuPassword = "" }
                .onChange(of: host.syncRevision) { _, _ in menuPassword = "" }
            } else {
              Copy(message).font(.caption).foregroundStyle(.orange).fixedSize(
                horizontal: false, vertical: true
              )
              .padding(.horizontal, 6)
            }
          }
        }
        ForEach(nodes) { node in
          Group {
            if let item = node.asset {
              assetRow(
                item, recent: recent?.matches(item) == true,
                connected: workspace.assetConnected(item, host: host))
            } else {
              Button {
                if searching {
                  if !temporaryFolds.insert(node.name).inserted { temporaryFolds.remove(node.name) }
                } else if let library = workspace.library {
                  library.jumpDirectory.toggleGroup(
                    node.name, host: host, saved: library.connectionOptions(for: host.id).assets)
                }
              } label: {
                HStack(spacing: 6) {
                  Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(folds.contains(node.name) ? 0 : 90)).frame(width: 14)
                  Text(verbatim: String(node.name.split(separator: "/").last ?? "")).lineLimit(1)
                  Spacer(minLength: 1)
                  Text(verbatim: String(node.count)).monospacedDigit()
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6).frame(
                  minHeight: 25
                ).contentShape(Rectangle())
              }.buttonStyle(SidebarButtonStyle()).help(node.name)
                .accessibilityValue(
                  preferences.text(folds.contains(node.name) ? "jms.collapsed" : "jms.expanded"))
            }
          }.padding(.leading, CGFloat(min(node.depth, 4)) * 10)
        }
        Button {
          workspace.assetBrowser = .init(id: host.id)
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "slider.horizontal.3").frame(width: 14)
            Copy("jms.manage").lineLimit(1)
          }.font(.caption).padding(.horizontal, 6).frame(minHeight: 26).frame(
            maxWidth: .infinity, alignment: .leading
          ).contentShape(Rectangle())
        }.foregroundStyle(palette.accentForeground)
          .buttonStyle(SidebarButtonStyle())
          .accessibilityIdentifier("jms.manage")
      }
      .task(id: preferences.jumpAutoRefresh && !searching) {
        guard preferences.jumpAutoRefresh, !searching else { return }
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(60)) } catch { return }
          workspace.refreshMenuIfNeeded(for: host)
        }
      }
      .onChange(of: workspace.search) { _, _ in temporaryFolds.removeAll() }
      .onChange(of: workspace.hostFilter) { _, _ in temporaryFolds.removeAll() }
      .disabled(workspace.openingHostID != nil || workspace.library?.isBusy == true)
    }

    private func submitPassword() {
      guard !menuPassword.isEmpty else { return }
      workspace.refreshMenu(for: host, password: menuPassword)
      menuPassword = ""
    }

    private func assetRow(_ item: JumpAsset, recent: Bool, connected: Bool) -> some View {
      let selected =
        workspace.selectedHostID == host.id && workspace.selectedAsset?.rowID == item.rowID
      let cached = workspace.cachedLogin(for: item, host: host)
      let account = cached ?? item.account
      let login = cached ?? item.accountLabel(preferences.text("jms.accountPair"))
      let issue = workspace.library?.jumpDirectory.issue(for: item, host: host)
      let progress = workspace.assetProgress(for: item, host: host)
      let info = account.isEmpty ? item.address : account + " · " + item.address
      return Button {
        workspace.favoriteSelection = nil
        workspace.selectedHostID = host.id
        workspace.selectedAsset = item
        if preferences.jumpSingleClick { open(item) }
      } label: {
        HStack(spacing: 6) {
          if progress != nil && issue == nil {
            ProgressView().controlSize(.mini).frame(width: 14)
          } else {
            Image(
              systemName: issue != nil
                ? "exclamationmark.triangle"
                : (item.pinned == true ? "pin.fill" : (item.valid ? "server.rack" : "cloud"))
            )
            .frame(width: 14).foregroundStyle(
              issue != nil ? Color.orange : (connected ? palette.success : Color.secondary))
          }
          VStack(alignment: .leading, spacing: 1) {
            Text.highlighted(item.title, query: workspace.search, palette: palette)
              .font(.system(size: 12.5, weight: .medium))
            Text.highlighted(
              (issue ?? progress).map(preferences.text) ?? info, query: workspace.search,
              palette: palette
            )
            .font(.system(size: 10.5)).foregroundStyle(.secondary)
          }.lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 1)
          if item.favorite == true {
            Image(systemName: "star.fill").font(.caption2).foregroundStyle(.orange)
          }
          if recent {
            Image(systemName: "clock").font(.caption2).foregroundStyle(.secondary).help(
              preferences.text("jms.last"))
          }
        }.padding(.horizontal, 6).frame(minHeight: 38).contentShape(Rectangle())
      }
      .buttonStyle(SidebarButtonStyle(selected: selected))
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(
        Text(
          verbatim: [
            item.title, login, item.address, item.group, item.note ?? "",
            issue.map(preferences.text) ?? "",
          ].filter { !$0.isEmpty }.joined(separator: "\n"))
      )
      .accessibilityIdentifier("jms.assetRow." + item.id.uuidString)
      .simultaneousGesture(
        TapGesture(count: 2).onEnded { if !preferences.jumpSingleClick { open(item) } }
      )
      .accessibilityAction(named: Text(preferences.text("action.connect"))) { open(item) }
      .contextMenu {
        Button(
          preferences.text(
            item.valid
              ? (connected ? "hosts.switchSession" : "action.connect") : "jms.queryAccounts")
        ) { open(item) }
        if item.valid {
          Button(preferences.text("hosts.openNewTab")) { open(item, newTab: true) }
          if !item.viaMenu || preferences.jumpAutoLogin {
            Button(preferences.text("jms.connectFiles")) { open(item, files: true) }
          }
        }
        if item.valid, let library = workspace.library {
          let local = library.connectionOptions(for: host.id).assets.contains { $0.id == item.id }
          Divider()
          Button(
            preferences.text(
              !local ? "jms.saveFavorite" : item.favorite == true ? "jms.unstar" : "jms.star")
          ) {
            workspace.toggleAsset(item, host: host, pin: false)
          }
          Button(
            preferences.text(!local ? "jms.savePin" : item.pinned == true ? "jms.unpin" : "jms.pin")
          ) {
            workspace.toggleAsset(item, host: host, pin: true)
          }
          if cached != nil {
            Button(preferences.text("jms.forgetLogin")) {
              library.jumpDirectory.forgetLogin(for: item, gateway: host.id)
            }
          }
          if local || item.viaMenu {
            Button(preferences.text("jms.edit")) {
              workspace.assetBrowser = .init(id: host.id, selection: item.id)
            }
          }
          if !item.viaMenu, let target = item.target(via: host.target) {
            Button(preferences.text("hosts.copyEndpoint")) {
              _ = copyToPasteboard(target.compactEndpoint)
            }
          }
        }
        Divider()
        Button(preferences.text("route.copyAsset")) { _ = copyToPasteboard(item.address) }
        Button(preferences.text("jms.manage")) { workspace.assetBrowser = .init(id: host.id) }
      }
    }
    private func open(_ item: JumpAsset, newTab: Bool = false, files: Bool = false) {
      Task { await workspace.openAsset(item, host: host, newTab: newTab, withFiles: files) }
    }
  }

  extension JumpAsset {
    var rowID: String { id.uuidString + "." + account }
  }
#endif
