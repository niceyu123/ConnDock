import SwiftUI

struct RemoteDirectoryTreeNode: Identifiable, Equatable, Sendable {
  let path: String
  let name: String
  let depth: Int
  var id: RemoteNameID { RemoteNameID(path) }

  static func flattened(
    subdirectoriesByPath: [RemoteNameID: [String]], expandedPaths: Set<RemoteNameID>
  ) -> [RemoteDirectoryTreeNode] {
    var result: [RemoteDirectoryTreeNode] = []
    func visit(path: String, name: String, depth: Int) {
      result.append(RemoteDirectoryTreeNode(path: path, name: name, depth: depth))
      guard depth < 32, expandedPaths.contains(RemoteNameID(path)),
        let children = subdirectoriesByPath[RemoteNameID(path)]
      else { return }
      for child in children {
        let childPath = path == "/" ? "/\(child)" : "\(path)/\(child)"
        visit(path: childPath, name: child, depth: depth + 1)
      }
    }
    visit(path: "/", name: "/", depth: 0)
    return result
  }
}

#if os(macOS)
  struct RemoteDirectoryTree: View {
    @Environment(AppPreferences.self) private var preferences
    @Environment(\.workspacePalette) private var palette
    let model: RemoteFilesModel
    @Binding var expandedPaths: Set<RemoteNameID>
    var shortcuts: [RemoteBookmark] = []

    var body: some View {
      let currentPath = model.path.map { RemoteNameID(RemoteFilesModel.normalizeTreePath($0)) }
      let nodes = model.treeNodes(expanded: expandedPaths)

      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 1) {
            if !shortcuts.isEmpty {
              ForEach(shortcuts) { item in
                Button {
                  model.browse(item.path)
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(palette.warning)
                    Text(verbatim: item.title).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                  }.font(.callout).padding(.horizontal, 6).frame(height: 23)
                }
                .buttonStyle(SidebarButtonStyle(selected: currentPath == RemoteNameID(item.path)))
                .disabled(model.isLoading || !model.isConnected)
                .help(Text(verbatim: item.path))
              }
              Divider().padding(.vertical, 3)
            }
            ForEach(nodes) { node in
              let isExpanded = expandedPaths.contains(node.id)
              let isCurrent = currentPath == node.id
              let isLoading = model.loadingTreePaths.contains(node.id)
              let knownEmpty =
                model.loadedTreePaths.contains(node.id)
                && (model.subdirectoriesByPath[node.id]?.isEmpty == true)

              HStack(spacing: 3) {
                Button {
                  toggleExpand(node.path)
                } label: {
                  Group {
                    if isLoading {
                      ProgressView().controlSize(.mini).scaleEffect(0.65)
                    } else if knownEmpty {
                      Color.clear
                    } else {
                      Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    }
                  }
                  .frame(width: 16, height: 22)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(knownEmpty || isLoading)

                Button {
                  selectFolder(node.path)
                } label: {
                  HStack(spacing: 5) {
                    Image(systemName: isExpanded ? "folder.fill" : "folder")
                      .font(.system(size: 11.5))
                      .foregroundStyle(isCurrent ? .primary : palette.folder)
                      .frame(width: 14)
                      .accessibilityHidden(true)
                    Text(verbatim: node.name)
                      .font(.system(size: 11.5, weight: isCurrent ? .medium : .regular))
                      .foregroundStyle(isCurrent ? .primary : .secondary)
                      .lineLimit(1)
                      .truncationMode(.middle)
                    Spacer(minLength: 2)
                  }
                  .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                  .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
              }
              .padding(.leading, CGFloat(node.depth) * 13 + 4)
              .padding(.trailing, 6)
              .background(
                isCurrent ? palette.selection : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
              )
              .id(node.id)
              .accessibilityIdentifier("sftp.tree.\(node.path)")
            }
          }
          .padding(.vertical, 4)
          .padding(.horizontal, 4)
        }
        .background(palette.panel)
        .onChange(of: currentPath) { _, path in
          if let path {
            withAnimation(WorkspaceMotion.selection) {
              scroll.scrollTo(path, anchor: .center)
            }
          }
        }
      }
      .accessibilityIdentifier("sftp.directoryTree")
    }

    private func toggleExpand(_ path: String) {
      if expandedPaths.contains(RemoteNameID(path)) {
        if !model.loadedTreePaths.contains(RemoteNameID(path)) {
          model.loadSubdirectories(of: path)
        } else {
          expandedPaths.remove(RemoteNameID(path))
        }
      } else {
        expandedPaths.insert(RemoteNameID(path))
        model.loadSubdirectories(of: path)
      }
    }

    private func selectFolder(_ path: String) {
      expandedPaths.insert(RemoteNameID(path))
      if model.path.map(RemoteFilesModel.normalizeTreePath)?.utf8.elementsEqual(path.utf8) != true {
        model.browse(path)
      } else if !model.loadedTreePaths.contains(RemoteNameID(path)) {
        model.loadSubdirectories(of: path)
      }
    }
  }
#endif
