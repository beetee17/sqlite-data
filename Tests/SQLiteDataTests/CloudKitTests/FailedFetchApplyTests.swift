#if canImport(CloudKit)
  import CloudKit
  import Foundation
  import SQLiteData
  import Testing

  extension BaseCloudKitTests {
    /// A fetched batch that fails to apply locally must still reach the
    /// local database later.
    ///
    /// The sync engine moves its position in the change stream past a batch
    /// when it delivers it (`MockSyncEngine.fetchChanges` advances
    /// `changeTag` before calling `handleEvent`, as `CKSyncEngine` advances
    /// its change token). `handleFetchedRecordZoneChanges` reports a failed
    /// write and returns normally, so nothing asks for the batch again: its
    /// records are skipped on this device until something edits them.
    ///
    /// The failure here is `SQLITE_BUSY`: another connection holds the write
    /// lock, as another process (a widget, an extension) can. In an app, a
    /// suspended database (GRDB's `Database.suspendNotification`) fails the
    /// same write the same way.
    @MainActor
    @Suite
    final class FailedFetchApplyTests: BaseCloudKitTests, @unchecked Sendable {
      /// Control: without the lock, the same setup delivers the record.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aFetchedRecordIsApplied() async throws {
        try saveListOnAnotherDevice()

        try await syncEngine.fetchChanges()

        #expect(try await localListTitles() == ["Personal"])
      }

      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      @Test func aBatchThatFailedToApplyIsAppliedOnALaterFetch() async throws {
        try saveListOnAnotherDevice()

        // Another connection holds the write lock while the batch arrives.
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true  // holds its transaction across accesses
        let otherProcess = try DatabaseQueue(path: userDatabase.database.path, configuration: configuration)
        try await otherProcess.writeWithoutTransaction { try $0.execute(sql: "BEGIN IMMEDIATE") }

        try await withKnownIssue {
          try await syncEngine.fetchChanges()
        } matching: {
          $0.description.contains("database is locked")
        }
        #expect(try await localListTitles() == [], "the batch should not have applied")

        // The lock is released and the engine fetches again.
        try await otherProcess.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
        try await syncEngine.fetchChanges()

        #expect(
          try await localListTitles() == ["Personal"],
          "the record is on the server but was never delivered again"
        )
        #expect(throws: Never.self) {
          try syncEngine.private.database.record(for: RemindersList.recordID(for: 1))
        }
      }

      /// On the server only: stored in the mock database without delivering it.
      @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
      private func saveListOnAnotherDevice() throws {
        let record = CKRecord(
          recordType: RemindersList.tableName,
          recordID: RemindersList.recordID(for: 1)
        )
        record.setValue(1, forKey: "id", at: now)
        record.setValue("Personal", forKey: "title", at: now)
        _ = try syncEngine.modifyRecords(scope: .private, saving: [record])
      }

      private func localListTitles() async throws -> [String] {
        try await userDatabase.read { db in
          try RemindersList.order(by: \.id).select(\.title).fetchAll(db)
        }
      }
    }
  }
#endif
