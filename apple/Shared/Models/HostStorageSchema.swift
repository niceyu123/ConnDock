import Foundation
import SwiftData

enum HostSchemaV2: VersionedSchema {
  static var versionIdentifier: Schema.Version { .init(2, 0, 0) }
  static var models: [any PersistentModel.Type] {
    [StoredHost.self, StoredHostGroup.self, StoredSyncRecord.self, StoredSyncState.self]
  }
}

enum HostMigrationPlan: SchemaMigrationPlan {
  static var schemas: [any VersionedSchema.Type] {
    [HostSchemaV1.self, HostSchemaV2.self, HostSchemaV3.self, HostSchemaV4.self, HostSchemaV5.self]
  }
  static var stages: [MigrationStage] {
    [
      .lightweight(fromVersion: HostSchemaV1.self, toVersion: HostSchemaV2.self),
      .lightweight(fromVersion: HostSchemaV2.self, toVersion: HostSchemaV3.self),
      .lightweight(fromVersion: HostSchemaV3.self, toVersion: HostSchemaV4.self),
      .lightweight(fromVersion: HostSchemaV4.self, toVersion: HostSchemaV5.self),
    ]
  }
}

enum HostSchemaV3: VersionedSchema {
  static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
  static var models: [any PersistentModel.Type] {
    [
      StoredHost.self, StoredHostGroup.self, StoredSyncRecord.self, StoredSyncState.self,
      StoredHostLabels.self,
    ]
  }
}

@Model final class StoredHostLabels {
  var hostID: UUID
  var labels: [String]
  init(hostID: UUID, labels: [String]) {
    self.hostID = hostID
    self.labels = labels
  }
}

enum HostSchemaV5: VersionedSchema {
  static var versionIdentifier: Schema.Version { .init(5, 0, 0) }
  static var models: [any PersistentModel.Type] {
    [
      StoredHost.self, StoredHostGroup.self, StoredHostLabels.self,
      StoredHostConnectionOptions.self,
    ]
  }
}

// Required to identify existing V2–V4 stores during migration to V5.
@Model final class StoredSyncRecord {
  var recordName: String
  var documentData: Data
  var systemFields: Data?
  var pending: Bool
  init(recordName: String, documentData: Data) {
    self.recordName = recordName
    self.documentData = documentData
    pending = true
  }
}

@Model final class StoredSyncState {
  var key: String
  var deviceID: UUID
  var clock: Int64
  var enabled: Bool
  var account: String?
  var engineState: Data?
  var lastSync: Date?
  init() {
    key = "private-v1"
    deviceID = UUID()
    clock = 0
    enabled = false
  }
}

enum HostTags {
  static func normalized(_ tags: [String]) throws -> [String] {
    guard tags.count <= 32 else { throw HostLibraryError.invalidHost }
    var seen: Set<String> = []
    var result: [String] = []
    for raw in tags {
      let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard tag.count <= 64,
        !tag.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else {
        throw HostLibraryError.invalidHost
      }
      if !tag.isEmpty, seen.insert(tag.lowercased()).inserted { result.append(tag) }
    }
    return result
  }
}
