#if canImport(CloudKit)
  import CloudKit
  import SQLiteData
  import Testing

  struct FetchDiagnosticsTests {
    @Test func countsOnlyTypesAndMarksAnEmptyBatchUnknown() {
      guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
      let selected = CKRecordZone.ID(zoneName: "selected")
      let other = CKRecordZone.ID(zoneName: "other")
      typealias Stage = SyncEngine.FetchDiagnostic.Stage

      #expect(
        Stage.summarizeBatch(
          modifications: [("attachments", other), ("attachments", selected), ("tasks", selected)],
          deletions: [("tasks", other)],
          defaultZone: selected
        ) == .recordBatch(
          modificationsByType: ["attachments": 2, "tasks": 1], deletionsByType: ["tasks": 1],
          containsDefaultZone: true
        )
      )
      #expect(
        Stage.summarizeBatch(
          modifications: [], deletions: [("tasks", other)], defaultZone: selected
        ) == .recordBatch(modificationsByType: [:], deletionsByType: ["tasks": 1], containsDefaultZone: false)
      )
      #expect(
        Stage.summarizeBatch(modifications: [], deletions: [], defaultZone: selected)
          == .recordBatch(modificationsByType: [:], deletionsByType: [:], containsDefaultZone: nil)
      )
    }
  }
#endif
