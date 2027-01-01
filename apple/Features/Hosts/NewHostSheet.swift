import SSHCoreBridge
import SwiftUI
import UniformTypeIdentifiers

struct NewHostSheet: View {
  @Environment(\.colorScheme) private var scheme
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
  @State private var keyImportTask: Task<Void, Never>?
  @State private var showKeyImporter = false
  @State private var errorKey: String?
  @State private var showAdvancedOptions = false
  @State private var showOrganizationOptions = false
  @State private var filesOnly = false
  @State private var jumpHostID: UUID?
  @State private var additionalJumps: [UUID] = []
  @State private var keepalive = 15
  @State private var routePickerVisible = false
  @State private var portEdited = false
  private enum Kind { case direct, gateway, route }
  @State private var allowInteractive = false
  @State private var bastionMode = false
  @State private var environmentBadge: HostEnvironmentBadge?
  @State private var showJumpServerHelper = false
  @State private var jumpServerUser = ""
  @State private var jumpServerAssetAccount = ""
  @State private var jumpServerAssetHost = ""
  @State private var agentSocket = ""
  @State private var agentFingerprint = ""
  private enum InlineTestStatus: Equatable {
    case idle
    case testing
    case succeeded(ms: Int)
    case failed(String)
  }

  @State private var showAgentDirectoryImporter = false
  @State private var agentDirectory: URL?
  @State private var inlineTestStatus: InlineTestStatus = .idle
  @State private var inlineTestSession: TerminalSession?
  @State private var inlineTestTask: Task<Void, Never>?
  @State private var inlineTestID: UUID?
  @State private var inlineHostKeyChallenge: HostKeyChallenge?
  @State private var inlineAuthChallenge: InteractiveChallenge?
  @State private var inlineAuthSession: TerminalSession?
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
    connectionOptions: HostConnectionOptions? = nil, initialGroupID: UUID? = nil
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
      _portEdited = State(initialValue: true)
      if let parts = QuickConnectSpec.assetParts(target.username) {
        _jumpServerUser = State(initialValue: parts.login)
        _jumpServerAssetAccount = State(initialValue: parts.account)
        _jumpServerAssetHost = State(initialValue: parts.address)
        _showJumpServerHelper = State(initialValue: true)
      }
    }
    let newGroup = host == nil && target == nil ? initialGroupID : nil
    _groupID = State(initialValue: host?.groupID ?? newGroup)
    _showOrganizationOptions = State(initialValue: newGroup != nil)
    _favorite = State(initialValue: host?.favorite ?? false)
    _notes = State(initialValue: host?.notes ?? "")
    _saveConfiguration = State(initialValue: persistenceAvailable && (host != nil || target == nil))
    _rememberCredential = State(
      initialValue: Self.defaultRememberCredential(for: host))
    if let connectionOptions {
      _showAdvancedOptions = State(initialValue: connectionOptions.hasAdvancedConnectionSettings)
      _filesOnly = State(initialValue: connectionOptions.filesOnly)
      _jumpHostID = State(initialValue: connectionOptions.jumpHostID)
      _additionalJumps = State(initialValue: connectionOptions.additionalJumps)
      _keepalive = State(initialValue: connectionOptions.keepaliveSeconds)
      _allowInteractive = State(initialValue: connectionOptions.allowInteractive)
      _bastionMode = State(initialValue: connectionOptions.bastionMode)
      _environmentBadge = State(initialValue: connectionOptions.environmentBadge)
      _agentFingerprint = State(initialValue: connectionOptions.agentFingerprint ?? "")
    }
  }

  static func defaultRememberCredential(for host: StoredHost?) -> Bool {
    host == nil || host?.credentialRef != nil
  }

  private var normalizedPort: String { port.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var socketPath: String { agentSocket.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var fingerprint: String {
    agentFingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var usedAsJump: Bool {
    guard let savedID else { return false }
    return workspace.library?.isJumpHost(savedID) == true
  }
  private var validJump: Bool {
    let ids = route
    if ids.isEmpty { return !routePickerVisible }
    guard !usedAsJump, Set(ids).count == ids.count, let library = workspace.library else {
      return false
    }
    return ids.allSatisfy {
      $0 != savedID && library.host($0) != nil && library.connectionOptions(for: $0).route.isEmpty
    }
  }

  private var normalizedHost: String {
    hostname.replacingOccurrences(of: "。", with: ".")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  #if os(macOS)
    // Only offer a fill action for an empty new configuration. Never replace an existing identity.
    private var pastedEndpoint: QuickConnectSpec? {
      guard savedID == nil, !testOnly, normalizedUsername.isEmpty,
        normalizedPort.isEmpty
          || (!portEdited && (normalizedPort == "22" || normalizedPort == "2222")),
        password.isEmpty, privateKey.isEmpty,
        passphrase.isEmpty,
        socketPath.isEmpty,
        let spec = QuickConnectSpec.parse(normalizedHost),
        !spec.username.contains(":") || spec.isJumpServerFormat
      else { return nil }
      return spec
    }
  #endif

  private var normalizedUsername: String {
    username.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var hasSavedAssets: Bool {
    savedID.map { workspace.library?.connectionOptions(for: $0).assets.isEmpty == false } ?? false
  }
  private var incompatibleLogin: Bool {
    hasSavedAssets && normalizedUsername.filter { $0 == "@" }.count > 1
  }
  private var draft: HostDraft? {
    guard keyImportTask == nil, validJump, !incompatibleLogin,
      HostDraft.validLabel(displayName, limit: 256),
      let port = UInt16(normalizedPort), port > 0,
      HostDraft.validHostname(normalizedHost), HostDraft.validUsername(normalizedUsername)
    else { return nil }
    var value = HostDraft(
      displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
      hostname: normalizedHost, port: port,
      username: normalizedUsername, authMethod: authentication
    )
    value.id = savedID
    value.revision = revision
    value.groupID = groupID
    value.favorite = favorite
    value.notes = notes
    value.tags = tags.components(separatedBy: CharacterSet(charactersIn: ",，"))
    value.connectionOptions = HostConnectionOptions(
      filesOnly: filesOnly, jumpHostID: jumpHostID,
      allowInteractive: allowInteractive || authentication == .keyboardInteractive,
      agentFingerprint: authentication == .agent ? fingerprint : nil,
      bastionMode: bastionMode, environmentBadge: environmentBadge)
    value.connectionOptions?.additionalJumps = additionalJumps
    value.connectionOptions?.keepaliveSeconds = keepalive
    if let savedID, let options = workspace.library?.connectionOptions(for: savedID) {
      value.connectionOptions?.assets = options.assets
    }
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
        guard socketPath.hasPrefix("/"), !fingerprint.isEmpty else { return nil }
        return .agent(socketPath: socketPath, fingerprint: fingerprint)
      #else
        return nil
      #endif
    }
    return enteredCredential?.request
  }

  var body: some View {
    NavigationStack {
      Form {
        #if os(macOS)
          Section {
            Picker(preferences.text("route.kind"), selection: kind) {
              Copy("host.direct").tag(Kind.direct)
              Text(verbatim: "JumpServer").tag(Kind.gateway)
              Copy("route.chain").tag(Kind.route)
            }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("route.kind")
            if bastionMode { Copy("route.gatewayHint").font(.caption).foregroundStyle(.secondary) }
            if routePickerVisible || jumpHostID != nil { routeEditor }
          }
        #endif
        Section {
          TextField(preferences.text("host.name"), text: $displayName).accessibilityIdentifier(
            "connectionName")
          if !HostDraft.validLabel(displayName, limit: 256) {
            fieldWarning("storage.error.invalidHost")
          }
          TextField(preferences.text("host.address"), text: $hostname).autocorrectionDisabled()
            .onChange(of: hostname) { _, value in
              if value.contains("。") {
                hostname = value.replacingOccurrences(of: "。", with: ".")
              }
            }
            .accessibilityIdentifier("connectionHost")
          if !hostname.isEmpty && !HostDraft.validHostname(normalizedHost) {
            #if os(macOS)
              if let spec = pastedEndpoint {
                HStack(spacing: 8) {
                  Text(verbatim: "\(spec.username)@\(spec.host):\(spec.port)")
                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                  Spacer(minLength: 0)
                  Button(preferences.text("host.fillEndpoint")) {
                    username = spec.username
                    hostname = spec.host
                    port = String(spec.port)
                    portEdited = true
                    if let parts = QuickConnectSpec.assetParts(spec.username) {
                      bastionMode = true
                      allowInteractive = true
                      showAdvancedOptions = true
                      showJumpServerHelper = true
                      jumpServerUser = parts.login
                      jumpServerAssetAccount = parts.account
                      jumpServerAssetHost = parts.address
                    }
                  }.controlSize(.small)
                }
              } else {
                fieldWarning("host.invalidAddress")
              }
            #else
              fieldWarning("host.invalidAddress")
            #endif
          }
          TextField(
            preferences.text("host.port"),
            text: Binding(
              get: { port },
              set: {
                port = $0
                portEdited = true
              })
          ).accessibilityIdentifier(
            "connectionPort")
          if (UInt16(normalizedPort) ?? 0) == 0 {
            fieldWarning("host.invalidPort")
          }
          TextField(preferences.text("host.username"), text: $username).autocorrectionDisabled()
            .accessibilityIdentifier("connectionUsername")
          if incompatibleLogin {
            fieldWarning("route.linked")
          } else if !username.isEmpty && !HostDraft.validUsername(normalizedUsername) {
            fieldWarning("host.invalidUsername")
          }
          Picker(preferences.text("host.environment"), selection: $environmentBadge) {
            Copy("host.env.none").tag(HostEnvironmentBadge?.none)
            ForEach(HostEnvironmentBadge.allCases) { badge in
              HStack(spacing: 6) {
                Circle().fill(badge.tintColor(in: scheme)).frame(width: 8, height: 8)
                Copy(badge.titleKey)
              }
              .tag(Optional(badge))
            }
          }
          .accessibilityIdentifier("connectionEnvironment")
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
            if !socketPath.isEmpty {
              Text(verbatim: AgentSocketAccess.setupCommands(socketPath: socketPath))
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
            Picker(preferences.text("route.keepalive"), selection: $keepalive) {
              Copy("route.keepaliveOff").tag(0)
              ForEach([15, 30, 60, 120], id: \.self) { seconds in
                Text(verbatim: String(format: preferences.text("route.seconds"), Int32(seconds)))
                  .tag(seconds)
              }
            }
            Toggle(preferences.text("host.bastionMode"), isOn: $bastionMode)
              .disabled(hasSavedAssets)
              .accessibilityIdentifier("connectionBastionMode")
            Copy("host.bastionModeNotice").font(.caption).foregroundStyle(.secondary)
            disclosureButton("host.jumpserver.helper", isExpanded: $showJumpServerHelper)
              .disabled(hasSavedAssets).accessibilityIdentifier("jumpServerHelperToggle")
            if showJumpServerHelper && !hasSavedAssets {
              TextField(preferences.text("host.jumpserver.user"), text: $jumpServerUser)
                .autocorrectionDisabled()
                .onChange(of: jumpServerUser) { _, _ in syncJumpServerUsernameIfReady() }
                .accessibilityIdentifier("jumpServerUser")
              TextField(
                preferences.text("host.jumpserver.assetAccount"), text: $jumpServerAssetAccount
              )
              .autocorrectionDisabled()
              .onChange(of: jumpServerAssetAccount) { _, _ in syncJumpServerUsernameIfReady() }
              .accessibilityIdentifier("jumpServerAssetAccount")
              TextField(preferences.text("host.jumpserver.assetHost"), text: $jumpServerAssetHost)
                .autocorrectionDisabled()
                .onChange(of: jumpServerAssetHost) { _, _ in syncJumpServerUsernameIfReady() }
                .accessibilityIdentifier("jumpServerAssetHost")
              Button(preferences.text("host.jumpserver.apply")) {
                applyJumpServerDirectFormat()
              }
              .disabled(!canApplyJumpServerHelper)
              .accessibilityIdentifier("jumpServerApply")
              Copy("host.jumpserver.hint").font(.caption).foregroundStyle(.secondary)
            }
            Toggle(preferences.text("host.filesOnly"), isOn: $filesOnly)
              .accessibilityIdentifier("connectionFilesOnly")
            Toggle(preferences.text("host.allowInteractive"), isOn: $allowInteractive)
              .accessibilityIdentifier("connectionAllowInteractive")
            if usedAsJump {
              Copy("storage.error.jumpInUse").font(.caption).foregroundStyle(.secondary)
            }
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
          Label {
            Copy(errorKey)
          } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
          }
          .foregroundStyle(WorkspacePalette(scheme: scheme).critical)
          .accessibilityIdentifier("connectionError")
        }
        if isSaving { ProgressView(preferences.text("host.saving")) }
      }
      .disabled(isSaving || inlineTestStatus == .testing)
      .formStyle(.grouped)
      #if os(macOS)
        .workspaceForm(WorkspacePalette(scheme: scheme))
        .safeAreaInset(edge: .top, spacing: 0) {
          HStack(spacing: WorkspaceMetrics.sectionGap) {
            Text(
              preferences.text(
                testOnly
                  ? "hosts.testConnection"
                  : savedID == nil ? "action.newHost" : "host.edit")
            )
            .font(.headline)
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            if let environmentBadge {
              HostEnvironmentLabel(badge: environmentBadge, compact: true)
            }
            if let draft {
              Text(verbatim: "\(draft.username)@\(draft.hostname):\(draft.port)")
              .font(.system(size: 11, design: .monospaced))
              .lineLimit(1).truncationMode(.middle)
              .foregroundStyle(.secondary)
              .help(Text(verbatim: "\(draft.username)@\(draft.hostname):\(draft.port)"))
            }
            closeButton
          }
          .padding(.horizontal, WorkspaceMetrics.sheetInset)
          .padding(.vertical, WorkspaceMetrics.sectionGap)
          .background(WorkspacePalette(scheme: scheme).panel)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          VStack(spacing: 0) {
            if inlineTestStatus != .idle {
              inlineTestBanner
              .padding(.horizontal, WorkspaceMetrics.sheetInset)
              .padding(.vertical, 9)
            }
            HStack(spacing: WorkspaceMetrics.sectionGap) {
              if !testOnly {
                if inlineTestStatus == .testing {
                  Button(preferences.text("host.cancelTest")) { cancelInlineTest() }
                  .buttonStyle(.bordered)
                } else {
                  testConnectionButton.buttonStyle(.bordered)
                }
              }
              Spacer()
              saveButton.buttonStyle(.bordered)
              .disabled(inlineTestStatus == .testing)
              connectButton.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
              .disabled(inlineTestStatus == .testing)
            }
            .padding(.horizontal, WorkspaceMetrics.sheetInset)
            .padding(.vertical, WorkspaceMetrics.sectionGap)
          }.background(WorkspacePalette(scheme: scheme).panel)
        }
      #else
        .navigationTitle(
          preferences.text(
            testOnly ? "hosts.testConnection" : savedID == nil ? "action.newHost" : "host.edit")
        )
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { closeButton }
          ToolbarItemGroup(placement: .confirmationAction) {
            if !testOnly { testConnectionButton }
            saveButton
            connectButton
          }
        }
      #endif
      .fileImporter(isPresented: $showKeyImporter, allowedContentTypes: [.data]) { result in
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
    .workspaceSheetStyle()
    .onChange(of: draft?.target) { _, _ in invalidateTestResult() }
    .onChange(of: draft?.connectionOptions) { _, _ in invalidateTestResult() }
    .onChange(of: enteredCredential) { _, _ in invalidateTestResult() }
    .onChange(of: agentSocket) { _, _ in invalidateTestResult() }
    .onChange(of: agentDirectory) { _, _ in invalidateTestResult() }
    .task {
      if let savedID {
        tags = workspace.library?.tags(for: savedID).joined(separator: ", ") ?? ""
        let options = workspace.library?.connectionOptions(for: savedID) ?? HostConnectionOptions()
        showAdvancedOptions = options.hasAdvancedConnectionSettings
        filesOnly = options.filesOnly
        jumpHostID = options.jumpHostID
        additionalJumps = options.additionalJumps
        keepalive = options.keepaliveSeconds
        allowInteractive = options.allowInteractive
        bastionMode = options.bastionMode
        environmentBadge = options.environmentBadge
        agentFingerprint = options.agentFingerprint ?? ""
        agentSocket = workspace.library?.agentSocket(for: savedID) ?? ""
      }
    }
    #if os(macOS)
      .frame(minWidth: 480, idealWidth: 560, minHeight: 410, idealHeight: 650)
    #endif
    .onDisappear {
      keyImportTask?.cancel()
      keyImportTask = nil
      cancelInlineTest()
      password = ""
      privateKey = ""
      passphrase = ""
    }
    .sheet(item: $inlineHostKeyChallenge) { challenge in
      HostKeySheet(challenge: challenge) { accept in
        resolveInlineTrust(challenge: challenge, accept: accept)
      }
    }
    .sheet(item: $inlineAuthChallenge) { challenge in
      InteractiveAuthenticationSheet(challenge: challenge) { responses in
        inlineAuthSession?.respondAuthentication(challenge, responses: responses)
        inlineAuthChallenge = nil
        inlineAuthSession = nil
      }
    }
  }

  @ViewBuilder
  private var inlineTestBanner: some View {
    switch inlineTestStatus {
    case .idle:
      EmptyView()
    case .testing:
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Copy("hosts.testingConnection")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
      }
      .accessibilityIdentifier("connectionTestStatus")
    case .succeeded(let ms):
      HStack(spacing: 8) {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
        Copy("hosts.testSucceeded")
          .font(.caption.weight(.medium))
          .foregroundStyle(.primary)
        Text(verbatim: "\(ms) ms")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
        Spacer()
      }
      .accessibilityIdentifier("connectionTestStatus")
    case .failed(let key):
      HStack(spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
        Copy(key)
          .font(.caption)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
        Spacer()
      }
      .accessibilityIdentifier("connectionTestStatus")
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
        Image(systemName: "chevron.right")
          .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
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

  private var closeButton: some View {
    Button {
      dismiss()
    } label: {
      Image(systemName: "xmark")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
        .frame(width: WorkspaceMetrics.iconButton, height: WorkspaceMetrics.iconButton)
        .contentShape(Rectangle())
    }
    #if os(macOS)
      .buttonStyle(SidebarButtonStyle())
    #else
      .buttonStyle(.plain)
    #endif
    .disabled(isSaving)
    .keyboardShortcut(.cancelAction)
    .accessibilityLabel(preferences.text("action.close"))
    .help(preferences.text("action.close"))
    .accessibilityIdentifier("connectionClose")
  }

  private var testConnectionButton: some View {
    Button(preferences.text("hosts.testConnection")) {
      runInlineTest()
    }
    .disabled(!canConnect || inlineTestStatus == .testing)
    .accessibilityIdentifier("connectionTest")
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

  private func fieldWarning(_ key: String) -> some View {
    SymbolLabel(key: key, symbol: "exclamationmark.triangle")
      .font(.callout)
      .foregroundStyle(.red)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func invalidateTestResult() {
    if inlineTestStatus != .idle { cancelInlineTest() }
  }

  private func cancelInlineTest() {
    inlineTestID = nil
    inlineTestStatus = .idle
    inlineTestTask?.cancel()
    inlineTestTask = nil
    inlineTestSession?.close()
    inlineTestSession = nil
    inlineHostKeyChallenge = nil
    inlineAuthChallenge = nil
    inlineAuthSession = nil
  }

  private func resolveInlineTrust(challenge: HostKeyChallenge, accept: Bool) {
    inlineHostKeyChallenge = nil
    guard let targetSession = inlineTestSession?.chain.first(where: { $0.id == challenge.id })
    else { return }
    if accept {
      do {
        try workspace.rememberTrustedHostKey(challenge)
      } catch {
        targetSession.localErrorKey = "ssh.error.trustStore"
        targetSession.confirmHostKey(challenge.fingerprint, accept: false)
        return
      }
    }
    targetSession.confirmHostKey(challenge.fingerprint, accept: accept)
  }

  private func runInlineTest() {
    guard let draft else { return }
    cancelInlineTest()
    errorKey = nil
    let testID = UUID()
    inlineTestID = testID
    inlineTestStatus = .testing
    let started = ContinuousClock.now
    let currentSavedID = savedID
    let currentRevision = revision
    let reuseCredential = canReuseCredential
    let entered = enteredCredential
    let enteredAuth = enteredAuthentication
    let currentAgentDirectory = agentDirectory
    let options = draft.connectionOptions ?? HostConnectionOptions()

    inlineTestTask = Task {
      defer {
        if inlineTestID == testID {
          inlineTestID = nil
          inlineTestTask = nil
        }
      }
      do {
        try Task.checkCancellation()
        var credential = entered
        if credential == nil, reuseCredential, let currentSavedID,
          let library = workspace.library, let host = library.host(currentSavedID)
        {
          guard host.target.hasSameIdentity(as: draft.target),
            host.syncRevision == currentRevision
          else {
            throw HostLibraryError.conflict
          }
          credential = try await library.credential(for: host)
        }
        try Task.checkCancellation()
        guard let authentication = enteredAuth ?? credential?.request else {
          throw HostLibraryError.credential
        }
        let hostID =
          (currentSavedID != nil && savedIdentity?.hasSameIdentity(as: draft.target) == true)
          ? currentSavedID : nil
        let session = try await workspace.prepareInlineTestSession(
          target: draft.target, authentication: authentication, sourceHostID: hostID,
          options: options, agentDirectory: currentAgentDirectory,
          onHostKey: { challenge in
            guard inlineTestID == testID else { return }
            inlineHostKeyChallenge = challenge
          },
          onAuthentication: { authSession in
            guard inlineTestID == testID else { return }
            if let challenge = authSession.authenticationChallenge {
              inlineAuthSession = authSession
              inlineAuthChallenge = challenge
            }
          }
        )
        guard !Task.isCancelled else {
          session.close()
          return
        }
        inlineTestSession = session
        while !Task.isCancelled && session.isActive && !session.testSucceeded {
          try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled else {
          session.close()
          return
        }
        if session.testSucceeded {
          let elapsed = started.duration(to: ContinuousClock.now)
          let ms = Int(
            max(
              1,
              elapsed.components.seconds * 1000
                + elapsed.components.attoseconds / 1_000_000_000_000_000))
          inlineTestStatus = .succeeded(ms: ms)
        } else {
          let key =
            session.localErrorKey
            ?? session.failure?.localizationKey
            ?? session.jumpSession?.localErrorKey
            ?? session.jumpSession?.failure?.localizationKey
            ?? "ssh.error.connectionFailed"
          inlineTestStatus = .failed(key)
        }
        session.close()
        if inlineTestSession?.id == session.id { inlineTestSession = nil }
        inlineHostKeyChallenge = nil
        inlineAuthChallenge = nil
        inlineAuthSession = nil
      } catch {
        guard !Task.isCancelled else { return }
        let key = (error as? HostLibraryError)?.localizationKey ?? "ssh.error.connectionFailed"
        inlineTestStatus = .failed(key)
      }
    }
  }

  private func perform(connect: Bool, save: Bool = true, asTest: Bool = false) async {
    guard !isSaving else { return }
    cancelInlineTest()
    guard let draft else { return }
    let originatingTab = workspace.selection
    let lifecycle = workspace.connectionLifecycleRevision
    isSaving = true
    defer { isSaving = false }
    do {
      let agentBookmark = try (authentication == .agent ? agentDirectory : nil).map { directory in
        try AgentSocketAccess(directory: directory, socketPath: socketPath).bookmark()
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
      if save && saveConfiguration {
        guard let library = workspace.library else { throw HostLibraryError.unavailable }
        let saved = try await library.saveHost(
          draft, credential: enteredCredential,
          rememberCredential: rememberCredential && self.authentication.needsCredential)
        hostID = saved.id
        if self.authentication == .agent { library.setAgentSocket(socketPath, for: saved.id) }
        if self.authentication == .agent, let agentBookmark {
          library.storeAgentAuthorization(agentBookmark, for: saved.id)
        }
        workspace.selectedHostID = saved.id
        #if os(macOS)
          if !connect { workspace.saveReceipt = UUID() }
        #endif
      } else if let savedID, savedIdentity?.hasSameIdentity(as: draft.target) == true {
        hostID = savedID
      }
      if connect, let authentication {
        guard !workspace.isBackgrounded, workspace.connectionLifecycleRevision == lifecycle,
          workspace.selection == originatingTab,
          workspace.tabs.contains(where: { $0.id == originatingTab })
        else { throw HostLibraryError.conflict }
        var connectionOptions = draft.connectionOptions ?? HostConnectionOptions()
        var directAsset: JumpAsset?
        var withFiles = false
        if hostID == nil, let pending = workspace.credentialAsset,
          let original = workspace.reconnectTarget,
          original.hasSameIdentity(as: draft.target), draft.connectionOptions?.bastionMode == true
        {
          guard let library = workspace.library, let gateway = library.host(pending.host),
            gateway.syncRevision == pending.revision,
            pending.asset.target(via: gateway.target)?.hasSameIdentity(as: draft.target) == true,
            draft.connectionOptions?.sameSession(as: library.connectionOptions(for: gateway.id))
              == true
          else { throw HostLibraryError.conflict }
          hostID = pending.host
          connectionOptions = library.connectionOptions(for: gateway.id)
          directAsset = pending.asset
          withFiles = pending.withFiles
        }
        try await workspace.connectPrepared(
          target: draft.target, authentication: authentication, sourceHostID: hostID,
          testOnly: testOnly || asTest, options: connectionOptions,
          newTab: workspace.editorOpensNewTab, agentDirectory: agentDirectory, asset: directAsset,
          withFiles: withFiles)
      }
      password = ""
      privateKey = ""
      passphrase = ""
      dismiss()
    } catch {
      errorKey = (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
    }
  }

  private var route: [UUID] {
    get { (jumpHostID.map { [$0] } ?? []) + additionalJumps }
    nonmutating set {
      jumpHostID = newValue.first
      additionalJumps = Array(newValue.dropFirst())
      routePickerVisible = true
    }
  }

  private var kind: Binding<Kind> {
    Binding(
      get: { routePickerVisible || jumpHostID != nil ? .route : bastionMode ? .gateway : .direct },
      set: { choice in
        if choice == .route {
          routePickerVisible = true
          return
        }
        if choice == .direct, let savedID,
          workspace.library?.connectionOptions(for: savedID).assets.isEmpty == false
        {
          errorKey = "route.linked"
          return
        }
        route = []
        routePickerVisible = false
        bastionMode = choice == .gateway
        if bastionMode {
          allowInteractive = true
          showAdvancedOptions = true
          if !portEdited && normalizedPort == "22" { port = "2222" }
        } else if !portEdited && normalizedPort == "2222" {
          port = "22"
        }
      })
  }

  @ViewBuilder private var routeEditor: some View {
    ForEach(Array(route.enumerated()), id: \.element) { index, id in
      HStack {
        Text(
          verbatim:
            "\(index+1). \(workspace.library?.host(id)?.title ?? preferences.text("storage.error.notFound"))"
        )
        Spacer()
        if index > 0 {
          Button {
            var ids = route
            ids.swapAt(index, index - 1)
            route = ids
          } label: {
            Image(systemName: "arrow.up")
          }
          .help(preferences.text("route.moveUp"))
        }
        Button {
          route = route.filter { $0 != id }
        } label: {
          Image(systemName: "minus.circle")
        }
        .help(preferences.text("route.remove"))
      }.buttonStyle(.borderless)
    }
    let available = (workspace.library?.hosts ?? []).filter {
      $0.id != savedID && !route.contains($0.id)
        && workspace.library?.connectionOptions(for: $0.id).route.isEmpty == true
    }
    Menu(preferences.text("route.add")) {
      ForEach(available) { host in
        Button {
          route = route + [host.id]
        } label: {
          Text(verbatim: "\(host.title) · \(host.target.compactEndpoint)")
        }
      }
    }.disabled(available.isEmpty || usedAsJump).accessibilityIdentifier("connectionJumpHost")
    Copy(usedAsJump ? "storage.error.jumpInUse" : "route.order").font(.caption).foregroundStyle(
      .secondary)
    if !validJump && !route.isEmpty { fieldWarning("storage.error.invalidHost") }
  }

  private var helperUsername: String? {
    let login = jumpServerUser.trimmingCharacters(in: .whitespacesAndNewlines)
    let account = jumpServerAssetAccount.trimmingCharacters(in: .whitespacesAndNewlines)
    let address = jumpServerAssetHost.replacingOccurrences(of: "。", with: ".").trimmingCharacters(
      in: .whitespacesAndNewlines)
    let value = "\(login)@\(account)@\(address)"
    guard !hasSavedAssets, HostDraft.validUsername(value),
      QuickConnectSpec.assetParts(value)?.login == login
    else { return nil }
    return value
  }
  private var canApplyJumpServerHelper: Bool { helperUsername != nil }

  private func syncJumpServerUsernameIfReady() {
    guard let helperUsername else { return }
    username = helperUsername
    if !portEdited && normalizedPort == "22" { port = "2222" }
    allowInteractive = true
    bastionMode = true
  }

  private func applyJumpServerDirectFormat() {
    guard let helperUsername, let assetHost = QuickConnectSpec.assetParts(helperUsername)?.address
    else { return }
    username = helperUsername
    if normalizedPort.isEmpty || (normalizedPort == "22" && !portEdited) {
      port = "2222"
    }
    if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      displayName = "\(assetHost) (JumpServer)"
    }
    allowInteractive = true
    bastionMode = true
  }

  private func importKey(_ result: Result<URL, Error>) {
    guard case .success(let url) = result else { return }
    keyImportTask?.cancel()
    keyImportTask = Task {
      defer { if !Task.isCancelled { keyImportTask = nil } }
      do {
        let content = try await Task.detached(priority: .userInitiated) {
          try Self.readKey(url)
        }.value
        guard !Task.isCancelled, authentication == .ed25519 else { return }
        guard let content else {
          errorKey = "ssh.error.invalidPrivateKey"
          return
        }
        privateKey = content
        keyName = url.lastPathComponent
        errorKey = nil
      } catch { if !Task.isCancelled { errorKey = "ssh.error.keyImport" } }
    }
  }

  nonisolated private static func readKey(_ url: URL) throws -> String? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
      return nil
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var data = try handle.read(upToCount: 128 * 1024 + 1) ?? Data()
    defer { data.resetBytes(in: data.indices) }
    let supportedHeaders = [
      "-----BEGIN OPENSSH PRIVATE KEY-----",
      "-----BEGIN RSA PRIVATE KEY-----",
      "-----BEGIN EC PRIVATE KEY-----",
      "-----BEGIN PRIVATE KEY-----",
    ]
    guard data.count <= 128 * 1024, let content = String(data: data, encoding: .utf8),
      supportedHeaders.contains(where: { content.contains($0) })
    else { return nil }
    return content
  }
}

struct HostKeySheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  let challenge: HostKeyChallenge
  var onDecision: ((Bool) -> Void)? = nil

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
            .font(.system(.body, design: .monospaced).weight(.medium))
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityIdentifier("hostKeyFingerprint")
        } header: {
          Copy("ssh.trust.fingerprint")
        }
        Section {
          SymbolLabel(key: "ssh.trust.explanation", symbol: "shield")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text("ssh.trust.title"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(preferences.text("action.cancel")) {
            decide(false)
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(preferences.text("ssh.trust.accept")) {
            decide(true)
          }
          .accessibilityIdentifier("trustHostKey")
        }
      }
    }
    .interactiveDismissDisabled()
    .workspaceSheetStyle()
    #if os(macOS)
      .frame(minWidth: 500, idealWidth: 580, minHeight: 340, idealHeight: 410)
    #endif
  }

  private func decide(_ accept: Bool) {
    if let onDecision {
      onDecision(accept)
    } else {
      workspace.resolveTrust(challenge: challenge, accept: accept)
    }
  }
}
