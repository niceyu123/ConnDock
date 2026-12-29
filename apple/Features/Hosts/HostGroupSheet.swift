import SwiftUI

struct HostGroupSheet: View {
  @Environment(AppPreferences.self) private var preferences
  @Environment(WorkspaceState.self) private var workspace
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var errorKey: String?
  private let id: UUID?
  private let revision: Int64?

  init(group: StoredHostGroup? = nil) {
    id = group?.id
    revision = group?.syncRevision
    _name = State(initialValue: group?.name ?? "")
  }

  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var duplicate: Bool {
    workspace.library?.groups.contains {
      $0.id != id && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
    } == true
  }

  var body: some View {
    NavigationStack {
      Form {
        TextField(preferences.text("group.name"), text: $name).accessibilityIdentifier("groupName")
          .onChange(of: name) { _, _ in errorKey = nil }
        if duplicate {
          Copy(HostLibraryError.duplicateGroup.localizationKey).foregroundStyle(.red)
        } else if trimmed.count > 64 {
          Copy("group.tooLong").foregroundStyle(.red)
        } else if let errorKey {
          Copy(errorKey).foregroundStyle(.red)
        }
      }
      .formStyle(.grouped)
      .navigationTitle(preferences.text(id == nil ? "group.new" : "group.rename"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(preferences.text("action.cancel")) { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(preferences.text("action.save")) {
            do {
              guard let library = workspace.library else { throw HostLibraryError.unavailable }
              if let id, let revision {
                try library.renameGroup(id, name: name, expectedRevision: revision)
              } else {
                try library.createGroup(name: name)
              }
              #if os(macOS)
                workspace.saveReceipt = UUID()
              #endif
              dismiss()
            } catch {
              errorKey =
                (error as? HostLibraryError)?.localizationKey ?? "storage.error.unavailable"
            }
          }.disabled(
            trimmed.isEmpty || trimmed.count > 64 || duplicate || workspace.library?.isBusy == true
          )
          .accessibilityIdentifier("groupSave")
        }
      }
    }
    #if os(macOS)
      .frame(width: 420, height: 240)
    #endif
    .workspaceSheetStyle()
  }
}
