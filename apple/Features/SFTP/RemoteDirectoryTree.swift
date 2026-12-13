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
    @Environment(\.colorScheme) private var scheme
    let model: RemoteFilesModel
    @Binding var expandedPaths: Set<RemoteNameID>

    var body: some View {
      let palette = WorkspacePalette(scheme: scheme)
      let currentPath = model.path.map { RemoteNameID(RemoteFilesModel.normalizeTreePath($0)) }
      let nodes = RemoteDirectoryTreeNode.flattened(
        subdirectoriesByPath: model.subdirectoriesByPath, expandedPaths: expandedPaths)

      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 1) {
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
            withAnimation(.easeOut(duration: 0.15)) {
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
