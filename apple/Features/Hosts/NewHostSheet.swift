import SSHCoreBridge
import SwiftUI
import UniformTypeIdentifiers

struct NewHostSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.dismiss) private var dismiss
  @State private var displayName = ""
  @State private var hostname = ""
  @State private var username = ""
  @State private var port = "22"
  @State private var authentication: HostAuthMethod = .password
  @State private var groupID: UUID?
  @State private var favorite = false
  @State private var notes = ""
  @State private var tags = ""
  @State private var password = ""
  #if os(macOS)
    @State private var showsPassword = false
  #endif
  @State private var privateKey = ""
  @State private var keyName = ""
  @State private var passphrase = ""
  @State private var saveConfiguration = true
  @State private var rememberCredential: Bool
  @State private var isSaving = false
  @State private var showKeyImporter = false
  @State private var errorKey: String?
  @State private var showAdvancedOptions = false
  @State private var showOrganizationOptions = false
  @State private var filesOnly = false
  @State private var jumpHostID: UUID?
  @State private var allowInteractive = false
  @State private var agentSocket = ""
  @State private var agentFingerprint = ""
  @State private var showAgentDirectoryImporter = false
  @State private var agentDirectory: URL?
  private let savedID: UUID?
  private let revision: Int64?
  private let savedIdentity: ConnectionTarget?
  private let hasSavedCredential: Bool
  #if os(macOS)
    private let needsPasswordForReconnect: Bool
  #endif
  private let testOnly: Bool

  init(
    host: StoredHost? = nil, target: ConnectionTarget? = nil, requireCredential: Bool = false,
    testOnly: Bool = false, persistenceAvailable: Bool = true,
    connectionOptions: HostConnectionOptions? = nil
  ) {
    savedID = host?.id
    revision = host?.syncRevision
    savedIdentity = host?.target
    hasSavedCredential = host?.credentialRef != nil && !requireCredential
    #if os(macOS)
      needsPasswordForReconnect =
        requireCredential && host?.target.resolvedAuthenticationMethod == .password
    #endif
    self.testOnly = testOnly
    let target = host?.target ?? target
    if let target {
      _displayName = State(initialValue: target.displayName)
      _hostname = State(initialValue: target.host)
      _username = State(initialValue: target.username)
      _port = State(initialValue: String(target.port))
      _authentication = State(initialValue: target.resolvedAuthenticationMethod)
    }
    _groupID = State(initialValue: host?.groupID)
    _favorite = State(initialValue: host?.favorite ?? false)
    _notes = State(initialValue: host?.notes ?? "")
    _saveConfiguration = State(initialValue: persistenceAvailable && (host != nil || target == nil))
    _rememberCredential = State(
      initialValue: host == nil || requireCredential || host?.credentialRef != nil)
    if let connectionOptions {
      _showAdvancedOptions = State(initialValue: connectionOptions.isAdvanced)
      _filesOnly = State(initialValue: connectionOptions.filesOnly)
      _jumpHostID = State(initialValue: connectionOptions.jumpHostID)
      _allowInteractive = State(initialValue: connectionOptions.allowInteractive)
      _agentFingerprint = State(initialValue: connectionOptions.agentFingerprint ?? "")
    }
  }

  private var draft: HostDraft? {
    guard let port = UInt16(port), port > 0 else { return nil }
    let normalizedHost =
      hostname
      .replacingOccurrences(of: "。", with: ".")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var value = HostDraft(
      displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
      hostname: normalizedHost, port: port,
      username: username.trimmingCharacters(in: .whitespacesAndNewlines), authMethod: authentication
    )
    guard !value.hostname.isEmpty, !value.username.isEmpty else { return nil }
    value.id = savedID
    value.revision = revision
    value.groupID = groupID
    value.favorite = favorite
    value.notes = notes
    value.tags = tags.components(separatedBy: CharacterSet(charactersIn: ",，"))
    value.connectionOptions = HostConnectionOptions(
      filesOnly: filesOnly, jumpHostID: jumpHostID,
      allowInteractive: allowInteractive || authentication == .keyboardInteractive,
      agentFingerprint: authentication == .agent ? agentFingerprint : nil)
    return value
  }

  private var enteredCredential: SavedCredential? {
    switch authentication {
    case .password: password.isEmpty ? nil : .password(password)
    case .ed25519:
      privateKey.isEmpty
        ? nil : .ed25519(privateKey: privateKey, passphrase: passphrase.isEmpty ? nil : passphrase)
    case .keyboardInteractive, .agent: nil
    }
  }
  private var canReuseCredential: Bool {
    guard hasSavedCredential, let savedIdentity, let draft else { return false }
    return draft.target.hasSameIdentity(as: savedIdentity)
  }
  private var canConnect: Bool {
    draft != nil && (enteredAuthentication != nil || canReuseCredential) && !isSaving
  }
  private var enteredAuthentication: AuthenticationRequest? {
    if authentication == .keyboardInteractive { return .keyboardInteractive }
    if authentication == .agent {
      #if os(macOS)
        guard agentSocket.hasPrefix("/"), !agentFingerprint.isEmpty else { return nil }
        return .agent(socketPath: agentSocket, fingerprint: agentFingerprint)
      #else
        return nil
      #endif
    }
    return enteredCredential?.request
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField(preferences.text("host.name"), text: $displayName).accessibilityIdentifier(
            "connectionName")
          TextField(preferences.text("host.address"), text: $hostname).autocorrectionDisabled()
            .onChange(of: hostname) { _, value in
              if value.contains("。") {
                hostname = value.replacingOccurrences(of: "。", with: ".")
              }
            }
            .accessibilityIdentifier("connectionHost")
          TextField(preferences.text("host.port"), text: $port).accessibilityIdentifier(
            "connectionPort")
          TextField(preferences.text("host.username"), text: $username).autocorrectionDisabled()
            .accessibilityIdentifier("connectionUsername")
        } header: {
          Copy("host.connection")
        }
        Section {
          Picker(preferences.text("host.authentication"), selection: $authentication) {
            ForEach(
              HostAuthMethod.allCases.filter { method in
                #if os(macOS)
                  true
                #else
                  method != .agent
                #endif
              }, id: \.self
            ) { method in
              Copy(method.titleKey).tag(method)
            }
          }.accessibilityIdentifier("connectionAuthentication")
          if authentication == .password {
            passwordField
            #if os(macOS)
              if needsPasswordForReconnect {
                Copy("host.passwordRequiredToReconnect")
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("connectionPasswordReconnectHint")
              }
            #endif
          } else if authentication == .ed25519 {
            Button {
              showKeyImporter = true
            } label: {
              SymbolLabel(key: "ssh.key.import", symbol: "doc.badge.plus")
            }
            .accessibilityIdentifier("importPrivateKey")
            if !keyName.isEmpty { Text(verbatim: keyName).font(.caption).textSelection(.enabled) }
            SecureField(preferences.text("ssh.key.passphrase"), text: $passphrase)
          } else if authentication == .agent {
            TextField(preferences.text("host.agentSocket"), text: $agentSocket)
              .autocorrectionDisabled()
              .accessibilityIdentifier("agentSocket")
            TextField(preferences.text("host.agentFingerprint"), text: $agentFingerprint)
              .autocorrectionDisabled()
              .accessibilityIdentifier("agentFingerprint")
            Button(preferences.text("host.agentAuthorize")) { showAgentDirectoryImporter = true }
              .accessibilityIdentifier("authorizeAgentDirectory")
            Button(preferences.text("host.agentDedicated")) {
              do {
                let directory = try AgentSocketAccess.dedicatedDirectory()
                agentDirectory = directory
                agentSocket = directory.appendingPathComponent("agent.sock").path
              } catch { errorKey = "storage.error.unavailable" }
            }
            if agentDirectory != nil { Copy("host.agentAuthorized").font(.caption) }
            if !agentSocket.isEmpty {
              Text(verbatim: AgentSocketAccess.setupCommands(socketPath: agentSocket))
                .font(.caption.monospaced()).textSelection(.enabled)
              Copy("host.agentSetupNotice").font(.caption).foregroundStyle(.secondary)
            }
            Copy("host.agentNotice").font(.caption).foregroundStyle(.secondary)
          } else {
            Copy("ssh.interactive.notice").font(.caption).foregroundStyle(.secondary)
          }
          if canReuseCredential {
            SymbolLabel(key: "host.savedCredentialAvailable", symbol: "key.fill").foregroundStyle(
              .secondary)
          }
          if hasSavedCredential && !canReuseCredential {
            Copy("host.identityChanged").foregroundStyle(.secondary)
          }
        } header: {
          Copy("host.authentication")
        }
        Section {
          disclosureButton("host.advanced", isExpanded: $showAdvancedOptions)
            .accessibilityIdentifier("advancedConnectionOptions")
          if showAdvancedOptions {
            Toggle(preferences.text("host.filesOnly"), isOn: $filesOnly)
              .accessibilityIdentifier("connectionFilesOnly")
            Toggle(preferences.text("host.allowInteractive"), isOn: $allowInteractive)
              .accessibilityIdentifier("connectionAllowInteractive")
            Picker(preferences.text("host.jump"), selection: $jumpHostID) {
              Copy("host.direct").tag(UUID?.none)
              ForEach(
                (workspace.library?.hosts ?? []).filter {
                  $0.id != savedID
                    && workspace.library?.connectionOptions(for: $0.id).jumpHostID == nil
                }
              ) { host in
                Text(verbatim: host.title).tag(Optional(host.id))
              }
            }.accessibilityIdentifier("connectionJumpHost")
            Copy("host.jumpNotice").font(.caption).foregroundStyle(.secondary)
          }
        }
        Section {
          Toggle(preferences.text("host.saveConfiguration"), isOn: $saveConfiguration)
            .disabled(workspace.library == nil).accessibilityIdentifier("saveHostToggle")
          if saveConfiguration {
            if authentication.needsCredential {
              Toggle(preferences.text("host.rememberCredential"), isOn: $rememberCredential)
                .accessibilityIdentifier("rememberCredentialToggle")
            }
            disclosureButton("host.organization", isExpanded: $showOrganizationOptions)
              .accessibilityIdentifier("hostOrganizationOptions")
            if showOrganizationOptions {
              Picker(preferences.text("hosts.groups"), selection: $groupID) {
                Copy("hosts.ungrouped").tag(UUID?.none)
                ForEach(workspace.library?.groups ?? []) { group in
                  Text(verbatim: group.name).tag(Optional(group.id))
                }
              }.accessibilityIdentifier("hostGroupPicker")
              Toggle(preferences.text("hosts.favorite"), isOn: $favorite)
              TextField(preferences.text("host.tags"), text: $tags)
                .accessibilityIdentifier("hostTags")
              TextField(preferences.text("host.notes"), text: $notes, axis: .vertical).lineLimit(
                2...4)
            }
          }
        } footer: {
          Copy(saveConfiguration ? "host.storageDetail" : "ssh.credentials.memoryOnly")
        }
        if let errorKey {
          Copy(errorKey).foregroundStyle(.red).accessibilityIdentifier("connectionError")
        }
        if isSaving { ProgressView(preferences.text("host.saving")) }
      }
      .disabled(isSaving)
      .formStyle(.grouped)
      .navigationTitle(
        preferences.text(
          testOnly ? "hosts.testConnection" : savedID == nil ? "action.newHost" : "host.edit")
      )
      #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
              cancelButton.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
              Spacer()
              saveButton.buttonStyle(.bordered)
              connectButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }.padding(16)
          }.background(.bar)
        }
      #else
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { cancelButton }
          ToolbarItemGroup(placement: .confirmationAction) {
            saveButton
            connectButton
          }
        }
      #endif
      .fileImporter(isPresented: $showKeyImporter, allowedContentTypes: [.item]) { result in
        importKey(result)
      }
      .fileImporter(isPresented: $showAgentDirectoryImporter, allowedContentTypes: [.folder]) {
        result in
        if case .success(let directory) = result { agentDirectory = directory }
      }
      #if os(iOS)
        .textInputAutocapitalization(.never)
      #endif
    }
    .interactiveDismissDisabled(isSaving)
    .task {
      if let savedID {
        tags = workspace.library?.tags(for: savedID).joined(separator: ", ") ?? ""
        let options = workspace.library?.connectionOptions(for: savedID) ?? HostConnectionOptions()
        showAdvancedOptions = options.isAdvanced
        filesOnly = options.filesOnly
        jumpHostID = options.jumpHostID
        allowInteractive = options.allowInteractive
        agentFingerprint = options.agentFingerprint ?? ""
        agentSocket = workspace.library?.agentSocket(for: savedID) ?? ""
      }
    }
    #if os(macOS)
      .frame(width: 540, height: 680)
    #endif
    .onDisappear {
      password = ""
      privateKey = ""
      passphrase = ""
    }
  }

  @ViewBuilder
  private var passwordField: some View {
    #if os(macOS)
      HStack(spacing: 8) {
        Group {
          if showsPassword {
            TextField(preferences.text("host.password"), text: $password)
              .autocorrectionDisabled()
          } else {
            SecureField(preferences.text("host.password"), text: $password)
          }
        }
        .accessibilityIdentifier("connectionPassword")

        let action = preferences.text(showsPassword ? "host.hidePassword" : "host.showPassword")
        Button {
          showsPassword.toggle()
        } label: {
          Image(systemName: showsPassword ? "eye.slash" : "eye")
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(action)
        .help(action)
        .accessibilityIdentifier("connectionPasswordVisibility")
      }
      .onDisappear { showsPassword = false }
    #else
      SecureField(preferences.text("host.password"), text: $password)
        .accessibilityIdentifier("connectionPassword")
    #endif
  }

  private func disclosureButton(_ key: String, isExpanded: Binding<Bool>) -> some View {
    Button {
      isExpanded.wrappedValue.toggle()
    } label: {
      HStack {
        Copy(key)
        Spacer()
        Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityValue(
      preferences.text(isExpanded.wrappedValue ? "groups.expanded" : "groups.collapsed"))
  }

  private var cancelButton: some View {
    Button(preferences.text("action.cancel")) { dismiss() }.disabled(isSaving)
  }

  private var saveButton: some View {
    Button(preferences.text("action.save")) { Task { await perform(connect: false) } }
      .disabled(draft == nil || !saveConfiguration || isSaving)
      .accessibilityIdentifier("connectionSave")
  }

  private var connectButton: some View {
    Button(preferences.text(testOnly ? "hosts.testConnection" : "action.connect")) {
      Task { await perform(connect: true) }
    }
    .disabled(!canConnect).accessibilityIdentifier("connectionConnect")
  }

  private func perform(connect: Bool) async {
    guard let draft else { return }
    let originatingTab = workspace.selection
    let lifecycle = workspace.connectionLifecycleRevision
    isSaving = true
    defer { isSaving = false }
    do {
      let agentBookmark = try (authentication == .agent ? agentDirectory : nil).map { directory in
        try AgentSocketAccess(directory: directory, socketPath: agentSocket).bookmark()
      }
      var credential = enteredCredential
      if connect && credential == nil, canReuseCredential, let savedID,
        let library = workspace.library, let host = library.host(savedID)
      {
        guard host.target.hasSameIdentity(as: draft.target), host.syncRevision == revision else {
          throw HostLibraryError.conflict
        }
        credential = try await library.credential(for: host)
      }
      let authentication = enteredAuthentication ?? credential?.request
      if connect && authentication == nil { throw HostLibraryError.credential }
      if connect {
        guard !workspace.isBackgrounded, workspace.connectionLifecycleRevision == lifecycle,
          workspace.selection == originatingTab,
          workspace.tabs.contains(where: { $0.id == originatingTab })
        else { throw HostLibraryError.conflict }
      }
      var hostID: UUID?
      if saveConfiguration {
        guard let library = workspace.library else { throw HostLibraryError.unavailable }
        let saved = try await library.saveHost(
          draft, credential: enteredCredential,
          rememberCredential: rememberCredential && self.authentication.needsCredential)
        hostID = saved.id
        if self.authentication == .agent { library.setAgentSocket(agentSocket, for: saved.id) }
        if self.authentication == .agent, let agentBookmark {
          library.storeAgentAuthorization(agentBookmark, for: saved.id)
        }
        workspace.selectedHostID = saved.id
      } else if let savedID, savedIdentity?.hasSameIdentity(as: draft.target) == true {
        hostID = savedID
      }
      if connect, let authentication {
        guard !workspace.isBackgrounded, workspace.connectionLifecycleRevision == lifecycle,
          workspace.selection == originatingTab,
          workspace.tabs.contains(where: { $0.id == originatingTab })
        else { throw HostLibraryError.conflict }
        try await workspace.connectPrepared(
          target: draft.target, authentication: authentication, sourceHostID: hostID,
          testOnly: testOnly, options: draft.connectionOptions ?? HostConnectionOptions(),
          agentDirectory: agentDirectory)
      }
      password = ""
      privateKey = ""
      passphrase = ""
      dismiss()
    } catch {
      errorKey = (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
    }
  }

  private func importKey(_ result: Result<URL, Error>) {
    do {
      let url = try result.get()
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      let data = try handle.read(upToCount: 128 * 1024 + 1) ?? Data()
      guard data.count <= 128 * 1024, let content = String(data: data, encoding: .utf8),
        content.contains("-----BEGIN OPENSSH PRIVATE KEY-----")
      else {
        errorKey = "ssh.error.invalidPrivateKey"
        return
      }
      privateKey = content
      keyName = url.lastPathComponent
      errorKey = nil
    } catch { errorKey = "ssh.error.keyImport" }
  }
}

struct HostKeySheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  let challenge: HostKeyChallenge

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent(preferences.text("host.address")) {
            Text(verbatim: "\(challenge.target.host):\(challenge.target.port)").textSelection(
              .enabled)
          }
          LabeledContent(preferences.text("ssh.trust.algorithm")) {
            Text(verbatim: challenge.algorithm)
          }
          Text(verbatim: challenge.fingerprint)
            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            .accessibilityIdentifier("hostKeyFingerprint")
        } header: {
          Copy("ssh.trust.fingerprint")
        }
        Section { Copy("ssh.trust.explanation") }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text("ssh.trust.title"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(preferences.text("action.cancel")) {
            workspace.resolveTrust(challenge: challenge, accept: false)
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(preferences.text("ssh.trust.accept")) {
            workspace.resolveTrust(challenge: challenge, accept: true)
          }
          .accessibilityIdentifier("trustHostKey")
        }
      }
    }
    .interactiveDismissDisabled()
    #if os(macOS)
      .frame(width: 600, height: 400)
    #endif
  }
}
