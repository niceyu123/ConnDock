import SwiftUI

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

struct SaveDownloadedFile: View {
  @Environment(AppPreferences.self) private var preferences
  let url: URL
  var onSaved: ((URL) -> Void)? = nil
  @State private var exporting = false
  @State private var errorKey: String?

  var body: some View {
    Button(preferences.text("sftp.saveLocal")) {
      #if os(macOS)
        guard !exporting else { return }
        exporting = true
        Task { await exportOnMac() }
      #else
        exporting = true
      #endif
    }
    .disabled(exporting)
    .accessibilityIdentifier("sftp.saveLocal")
    #if os(iOS)
      .sheet(isPresented: $exporting) { DocumentExportPicker(url: url) { exporting = false } }
    #endif
    .alert(
      preferences.text("common.error"),
      isPresented: Binding(get: { errorKey != nil }, set: { if !$0 { errorKey = nil } })
    ) {
      Button(preferences.text("action.done")) { errorKey = nil }
    } message: {
      Copy(errorKey ?? "sftp.error.export")
    }
  }

  #if os(macOS)
    @MainActor private func exportOnMac() async {
      defer { exporting = false }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = url.lastPathComponent
      panel.canCreateDirectories = true
      guard await panel.begin() == .OK, let destination = panel.url else { return }
      do {
        try await FileExportIO.copy(source: url, destination: destination)
        onSaved?(destination)
      } catch {
        errorKey = "sftp.error.export"
      }
    }
  #endif
}

#if os(macOS)
  enum FileExportIO {
    private static func runCopy<Result: Sendable>(_ copy: @escaping @Sendable () throws -> Result)
      async throws -> Result
    {
      let work = Task.detached {
        try Task.checkCancellation()
        return try copy()
      }
      return try await withTaskCancellationHandler {
        try await work.value
      } onCancel: {
        work.cancel()
      }
    }

    static func copy(source: URL, destination: URL, consumeTemporary: Bool = false) async throws {
      try await runCopy {
        guard source.standardizedFileURL != destination.standardizedFileURL else {
          throw CocoaError(.fileWriteFileExists)
        }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let staging = try manager.url(
          for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination,
          create: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(source.lastPathComponent)
        try Task.checkCancellation()
        try stage(source, at: copy, consumeTemporary: consumeTemporary)
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
          _ = try manager.replaceItemAt(destination, withItemAt: copy)
        } else {
          try manager.moveItem(at: copy, to: destination)
        }
        if consumeTemporary { try? manager.removeItem(at: source) }
      }
    }

    static func copyIntoDirectory(source: URL, directory: URL, fileName: String) async throws -> URL
    {
      try await runCopy {
        let manager = FileManager.default
        if !manager.fileExists(atPath: directory.path) {
          try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let destination = directory.appendingPathComponent(fileName)
        let staging = try manager.url(
          for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination,
          create: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(destination.lastPathComponent)
        try Task.checkCancellation()
        try stage(source, at: copy, consumeTemporary: true)
        try Task.checkCancellation()
        // Publish once without replacing a file created by another task or application.
        let ext = destination.pathExtension
        let stem = ext.isEmpty ? fileName : String(fileName.dropLast(ext.count + 1))
        for index in 0...10000 {
          try Task.checkCancellation()
          let suffix = index == 10000 ? UUID().uuidString : String(index)
          let nextName = "\(stem) (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)")
          let target = index == 0 ? destination : directory.appendingPathComponent(nextName)
          if manager.fileExists(atPath: target.path) { continue }
          do {
            try manager.moveItem(at: copy, to: target)
            try? manager.removeItem(at: source)
            return target
          } catch let error as CocoaError where error.code == .fileWriteFileExists {
            continue
          }
        }
        throw CocoaError(.fileWriteFileExists)
      }
    }

    private static func stage(_ source: URL, at destination: URL, consumeTemporary: Bool) throws {
      // Stage a copy-on-write clone on APFS. Keep the original until publication
      // succeeds, including when cancelled between staging and publication.
      if consumeTemporary, clonefile(source.path, destination.path, 0) == 0 {
        return
      }
      let input = try FileHandle(forReadingFrom: source)
      defer { try? input.close() }
      guard
        FileManager.default.createFile(
          atPath: destination.path, contents: nil,
          attributes: [.posixPermissions: 0o600])
      else { throw CocoaError(.fileWriteUnknown) }
      let output = try FileHandle(forWritingTo: destination)
      do {
        while true {
          try Task.checkCancellation()
          guard let chunk = try input.read(upToCount: TransferDiskFile.chunkBytes), !chunk.isEmpty
          else { break }
          try output.write(contentsOf: chunk)
        }
        try output.close()
      } catch {
        try? output.close()
        throw error
      }
    }
  }
#else
  private struct DocumentExportPicker: UIViewControllerRepresentable {
    let url: URL
    let completed: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completed: completed) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
      let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
      picker.delegate = context.coordinator
      return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
      let completed: () -> Void
      init(completed: @escaping () -> Void) { self.completed = completed }
      func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completed() }
      func documentPicker(
        _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
      ) { completed() }
    }
  }
#endif
