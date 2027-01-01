#if os(macOS)
  import SwiftUI

  struct JumpServerAssets: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(WorkspaceState.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let gateway: StoredHost
    let connect: (JumpAsset) -> Void
    @State private var origin: String
    @State private var token = ""
    @State private var scheme = JumpServerClient.Scheme.bearer
    @State private var revision: Int64
    @State private var remote: [PermittedAsset] = []
    @State private var query = ""
    @State private var group = ""
    @State private var showAPI = false
    @State private var draft = JumpAsset(name: "", address: "", account: "")
    @State private var accounts: [JumpAccount] = []
    @State private var activeRemote: UUID?
    @State private var message: String?
    @State private var changes: JumpAssetDirectory.ChangeCount?
    @State private var pending: Task<Void, Never>?
    @State private var generation = 0
    @State private var deleting: JumpAsset?

    init(
      gateway: StoredHost, listing: JumpAssetDirectory.Listing? = nil, selection: UUID? = nil,
      local: JumpAsset? = nil,
      connect: @escaping (JumpAsset) -> Void
    ) {
      self.gateway = gateway
      self.connect = connect
      let host = gateway.hostname
      _origin = State(
        initialValue: listing?.origin
          ?? ("https://" + (host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host))
      )
      if let local { _draft = State(initialValue: local) }
      if let listing {
        _remote = State(initialValue: listing.assets)
        if local == nil, let selected = listing.assets.first(where: { $0.id == selection }) {
          _activeRemote = State(initialValue: selected.id)
          _accounts = State(initialValue: listing.accounts[selected.id] ?? [])
          _draft = State(
            initialValue: JumpAsset(
              name: selected.name, address: selected.address, account: "",
              group: selected.groups.first ?? ""))
          _showAPI = State(initialValue: true)
          _message = State(
            initialValue: listing.ambiguous.contains(selected.address.lowercased())
              ? "jms.ambiguous" : "jms.queryHint")
        }
      }
      _revision = State(initialValue: gateway.syncRevision)
    }
    private var saved: [JumpAsset] {
      workspace.library?.connectionOptions(for: gateway.id).assets ?? []
    }
    private var menuRows: [JumpAsset] {
      let local = Set(saved.map(\.id))
      return workspace.assetRows(for: gateway).filter { $0.viaMenu && !local.contains($0.id) }
    }
    private var groups: [String] {
      Set(saved.map(\.group) + menuRows.map(\.group) + remote.flatMap(\.groups)).filter {
        !$0.isEmpty
      }.sorted()
    }
    private var resolved: JumpAsset {
      var item = draft
      if activeRemote != nil {
        item.remoteID = activeRemote
        item.accountName = accounts.first(where: { $0.username == item.account })?.name
      }
      return item
    }
    private var valid: Bool {
      draft.target(via: gateway.target) != nil
        && (activeRemote == nil
          || accounts.contains(where: { $0.username == draft.account && !$0.ambiguous }))
        && pending == nil && gateway.syncRevision == revision
    }

    var body: some View {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Image(systemName: "shield.lefthalf.filled").foregroundStyle(.tint)
          VStack(alignment: .leading) {
            Copy("jms.assets").font(.title2.bold())
            Text(verbatim: gateway.target.compactEndpoint).font(.callout.monospaced())
              .foregroundStyle(.secondary)
          }
          Spacer()
          Button(preferences.text("jms.sync")) { showAPI.toggle() }
          Button(preferences.text("action.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        if showAPI { apiControls }
        if let changes, message == "jms.loaded" || message == "jms.noAssets" {
          Text(
            verbatim: String(
              format: preferences.text("jms.changeCounts"), remote.count, changes.added,
              changes.changed, changes.removed)
          ).font(.callout).foregroundStyle(.secondary)
        } else if let message {
          Copy(message).font(.callout).foregroundStyle(.secondary)
        }
        if revision != gateway.syncRevision {
          Copy("storage.error.conflict").foregroundStyle(.orange)
        }
        Divider()
        HStack(spacing: 18) {
          VStack {
            HStack {
              TextField(preferences.text("jms.search"), text: $query).textFieldStyle(.roundedBorder)
              Picker(preferences.text("jms.group"), selection: $group) {
                Copy("jms.all").tag("")
                ForEach(groups, id: \.self) { name in Text(verbatim: name).tag(name) }
              }.labelsHidden().frame(maxWidth: 130)
            }
            assetList
          }.frame(minWidth: 320)
          Divider()
          editor.frame(width: 290)
        }
      }
      .padding(20).frame(minWidth: 720, idealWidth: 780, minHeight: 505, idealHeight: 550)
      .onChange(of: origin) { _, _ in
        workspace.library?.jumpDirectory.clearAPI(gateway.id)
        resetRemote()
        token = ""
      }
      .onChange(of: scheme) { _, _ in
        workspace.library?.jumpDirectory.clearAPI(gateway.id)
        resetRemote()
        token = ""
      }
      .onChange(of: token) { _, _ in
        cancel()
        if activeRemote != nil {
          accounts = []
          draft.account = ""
        }
      }
      .onDisappear {
        cancel()
        token = ""
      }
      .alert(
        preferences.text("jms.removeConfirm"),
        isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
        presenting: deleting
      ) { item in
        Button(preferences.text("action.cancel"), role: .cancel) {}
        Button(preferences.text("action.delete"), role: .destructive) {
          store(saved.filter { $0.id != item.id })
        }
      } message: { item in
        Text(verbatim: item.address)
      }
    }

    private var apiControls: some View {
      VStack(alignment: .leading, spacing: 7) {
        HStack {
          TextField(preferences.text("jms.origin"), text: $origin).textFieldStyle(.roundedBorder)
          Picker(preferences.text("jms.scheme"), selection: $scheme) {
            Text(verbatim: "Bearer").tag(JumpServerClient.Scheme.bearer)
            Text(verbatim: "Token").tag(JumpServerClient.Scheme.token)
          }.labelsHidden().fixedSize()
          SecureField(preferences.text("jms.token"), text: $token).textFieldStyle(.roundedBorder)
          if pending != nil {
            ProgressView().controlSize(.small)
            Button(preferences.text("action.cancel")) { cancel() }
          } else {
            Button(preferences.text("jms.refresh")) { load(nil) }.disabled(token.isEmpty)
          }
        }
        HStack {
          Copy("jms.apiHint").font(.caption).foregroundStyle(.secondary)
          Spacer()
          if workspace.library?.jumpDirectory.listing(for: gateway) != nil {
            Button(preferences.text("jms.clearOnline")) {
              workspace.library?.jumpDirectory.clearAPI(gateway.id)
              resetRemote()
              token = ""
            }.controlSize(.small)
          }
        }
      }
    }
    private func matches(_ text: String, _ labels: [String]) -> Bool {
      (group.isEmpty || labels.contains(group))
        && (query.isEmpty || text.localizedCaseInsensitiveContains(query))
    }
    private func row(_ title: String, _ address: String, _ detail: String, selected: Bool)
      -> some View
    {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: title.isEmpty ? address : title).fontWeight(.medium)
        Text(verbatim: address + "  " + detail).font(.caption.monospaced()).foregroundStyle(
          .secondary)
      }.lineLimit(1).truncationMode(.middle).padding(7).frame(
        maxWidth: .infinity, alignment: .leading
      )
      .background(
        selected ? Color.accentColor.opacity(0.15) : Color.clear,
        in: RoundedRectangle(cornerRadius: 6)
      )
      .contentShape(Rectangle())
    }
    private var assetList: some View {
      List {
        Section(preferences.text("jms.local")) {
          ForEach(
            saved.filter {
              matches(
                $0.searchableText,
                [$0.group])
            }
          ) { item in
            row(
              item.name, item.address,
              [item.accountLabel(preferences.text("jms.accountPair")), item.group].joined(
                separator: " "),
              selected: draft.id == item.id
            )
            .onTapGesture(count: 2) { open(item) }
            .onTapGesture {
              cancel()
              activeRemote = nil
              accounts = []
              draft = item
              message = nil
            }
            .contextMenu {
              Button(preferences.text("action.connect")) { open(item) }
              Button(preferences.text("action.delete"), role: .destructive) { deleting = item }
            }
            .accessibilityAction { open(item) }
          }
          if saved.isEmpty { Copy("jms.empty").font(.callout).foregroundStyle(.secondary) }
        }
        if !menuRows.isEmpty {
          Section(preferences.text("jms.sshAssets")) {
            ForEach(menuRows.filter { matches($0.searchableText, [$0.group]) }) { item in
              row(item.name, item.address, item.group, selected: draft.id == item.id)
                .onTapGesture(count: 2) { open(item) }
                .onTapGesture {
                  cancel()
                  activeRemote = nil
                  accounts = []
                  draft = item
                  message = nil
                }
                .accessibilityAction { open(item) }
            }
          }
        }
        if !remote.isEmpty {
          Section(preferences.text("jms.permitted")) {
            ForEach(remote.filter { matches($0.name + " " + $0.address, $0.groups) }) { item in
              row(
                item.name, item.address, item.groups.joined(separator: " / "),
                selected: activeRemote == item.id
              )
              .onTapGesture(count: 2) { load(item, connectIfUnique: true) }
              .onTapGesture { load(item) }
              .accessibilityAddTraits(.isButton)
              .accessibilityAction { load(item) }
            }
          }
        }
      }.listStyle(.inset)
    }
    private var editor: some View {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Copy("jms.asset").font(.headline)
          Spacer()
          Button(preferences.text("jms.new")) { clear() }
        }
        field("host.name", $draft.name)
        field("host.jumpserver.assetHost", $draft.address).disabled(activeRemote != nil)
          .onChange(of: draft.address) { _, new in
            if activeRemote == nil,
              !saved.contains(where: { $0.id == draft.id && $0.address == new })
            {
              draft.menuEntry = nil
              draft.remoteID = nil
              draft.accountName = nil
            }
          }
        if activeRemote != nil {
          Picker(preferences.text("host.jumpserver.assetAccount"), selection: $draft.account) {
            Copy("jms.choose").tag("")
            ForEach(accounts.filter { !$0.ambiguous }) { login in
              Text(verbatim: login.label(preferences.text("jms.accountPair"))).tag(login.username)
            }
          }.disabled(!accounts.contains { !$0.ambiguous })
          if accounts.contains(where: \.ambiguous) {
            Copy("jms.accountConflict").font(.caption).foregroundStyle(.orange)
          }
          if let selected = remote.first(where: { $0.id == activeRemote }), accounts.isEmpty {
            Button(preferences.text("jms.queryAccounts")) { load(selected) }
              .disabled(token.isEmpty || pending != nil || ambiguous(selected.address))
          }
        } else {
          if draft.viaMenu { Copy("jms.menuAccount").font(.caption).foregroundStyle(.secondary) }
          field("jms.login", $draft.account)
            .onChange(of: draft.account) { old, new in
              if !new.isEmpty { draft.menuEntry = nil }
              if activeRemote == nil,
                !saved.contains(where: { $0.id == draft.id && $0.account == new })
              {
                draft.accountName = nil
              }
            }
          if draft.accountName != nil {
            Text(verbatim: draft.accountLabel(preferences.text("jms.accountPair"))).font(.caption)
              .foregroundStyle(.secondary)
          }
        }
        field("jms.group", $draft.group)
        field(
          "jms.note",
          Binding(get: { draft.note ?? "" }, set: { draft.note = $0.isEmpty ? nil : $0 }))
        if let issue = workspace.library?.jumpDirectory.issue(for: resolved, host: gateway),
          draft.valid
        {
          Copy(issue).font(.caption).foregroundStyle(.orange)
        }
        if !draft.viaMenu, let target = draft.target(via: gateway.target) {
          Text(verbatim: target.compactEndpoint).font(.caption.monospaced()).textSelection(.enabled)
        }
        Spacer()
        HStack {
          Button(preferences.text("jms.save")) {
            var updated = saved.filter {
              $0.id != draft.id && !($0.account == draft.account && $0.address == draft.address)
            }
            updated.append(resolved)
            store(updated)
          }.disabled(
            !valid
              || saved.contains {
                $0.id != draft.id && $0.account == draft.account && $0.address == draft.address
              })
          Spacer()
          Button(preferences.text("action.connect")) { open(resolved) }
            .buttonStyle(.borderedProminent).disabled(!valid)
        }
      }.padding(.vertical, 6)
    }
    private func field(_ key: String, _ value: Binding<String>) -> some View {
      VStack(alignment: .leading, spacing: 4) {
        Copy(key).font(.callout).foregroundStyle(.secondary)
        TextField(preferences.text(key), text: value, prompt: Text(verbatim: "")).labelsHidden()
          .textFieldStyle(.roundedBorder)
          .accessibilityIdentifier("asset." + key)
      }
    }
    private func store(_ items: [JumpAsset]) {
      guard let library = workspace.library else { return }
      do {
        try library.updateAssets(items, for: gateway, revision: revision)
        revision = gateway.syncRevision
        clear()
        group = ""
      } catch {
        message = (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
      }
    }
    private func ambiguous(_ address: String) -> Bool {
      remote.lazy.filter { $0.address.caseInsensitiveCompare(address) == .orderedSame }.prefix(2)
        .count > 1
    }
    private func open(_ item: JumpAsset) {
      if let issue = workspace.library?.jumpDirectory.issue(for: item, host: gateway) {
        message = issue
        return
      }
      guard !ambiguous(item.address),
        workspace.library?.jumpDirectory.listing(for: gateway)?.ambiguous.contains(
          item.address.lowercased()) != true
      else {
        message = "jms.ambiguous"
        return
      }
      guard item.valid, revision == gateway.syncRevision,
        workspace.library?.host(gateway.id) === gateway
      else {
        message = "storage.error.conflict"
        return
      }
      cancel()
      var destination = item
      if let id = activeRemote, item.remoteID == id, !saved.contains(where: { $0.id == item.id }) {
        destination.id = id
      }
      connect(destination)
      dismiss()
    }
    private func cancel() {
      generation += 1
      pending?.cancel()
      pending = nil
    }
    private func clear() {
      cancel()
      activeRemote = nil
      accounts = []
      draft = JumpAsset(name: "", address: "", account: "")
      message = nil
    }
    private func resetRemote() {
      cancel()
      if activeRemote != nil { clear() }
      remote = []
      group = ""
      message = nil
    }
    private func load(_ item: PermittedAsset?, connectIfUnique: Bool = false) {
      cancel()
      let request = generation
      message = nil
      if let item {
        activeRemote = item.id
        accounts = []
        draft = JumpAsset(
          name: item.name, address: item.address, account: "", group: item.groups.first ?? "")
        guard !ambiguous(item.address) else {
          message = "jms.ambiguous"
          return
        }
        if token.isEmpty {
          accounts = workspace.library?.jumpDirectory.listing(for: gateway)?.accounts[item.id] ?? []
          if accounts.count == 1, !accounts[0].ambiguous {
            draft.account = accounts[0].username
            if connectIfUnique { open(resolved) }
          }
          if accounts.isEmpty {
            showAPI = true
            message = "jms.queryHint"
          }
          return
        }
      }
      let input = (origin, token, scheme)
      pending = Task {
        defer { if generation == request { pending = nil } }
        do {
          let client = try JumpServerClient(origin: input.0, token: input.1, scheme: input.2)
          if let item {
            let result = try await client.accounts(for: item)
            guard generation == request, gateway.syncRevision == revision,
              workspace.library?.host(gateway.id) === gateway
            else { return }
            workspace.library?.jumpDirectory.setAccounts(
              result, for: item, gateway: gateway, origin: origin)
            accounts = result
            if result.count == 1, !result[0].ambiguous {
              draft.account = result[0].username
              if connectIfUnique { open(resolved) }
            }
            if result.isEmpty { message = "jms.noAccounts" }
          } else {
            let result = try await client.assets()
            guard generation == request, gateway.syncRevision == revision,
              workspace.library?.host(gateway.id) === gateway
            else { return }
            changes = workspace.library?.jumpDirectory.refresh(result, origin: origin, for: gateway)
            if activeRemote != nil {
              activeRemote = nil
              accounts = []
              draft = JumpAsset(name: "", address: "", account: "")
            }
            remote = result
            group = ""
            message = result.isEmpty ? "jms.noAssets" : "jms.loaded"
          }
        } catch {
          guard generation == request else { return }
          let key = (error as? JumpServerClient.Issue)?.key ?? "jms.failed"
          if let item, ["jms.noSSH", "jms.changed", "jms.denied"].contains(key),
            gateway.syncRevision == revision
          {
            workspace.library?.jumpDirectory.deny(key, item: item, host: gateway, origin: origin)
          }
          message = key
        }
      }
    }
  }
#endif
