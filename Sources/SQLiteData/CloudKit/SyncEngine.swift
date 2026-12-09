#if canImport(CloudKit)
  public import CloudKit
  package import ConcurrencyExtras
  import Dependencies
  public import GRDB
  public import IssueReporting
  import OrderedCollections
  public import OSLog
  import Observation
  public import StructuredQueries
  import StructuredQueriesSQLite
  #if EXCLUDE_EXPORTS
    public import StructuredQueriesSQLiteCore
  #endif
  import SwiftData
  import TabularData

  #if canImport(UIKit)
    import UIKit
  #endif

  /// An object that manages the synchronization of local and remote SQLite data.
  ///
  /// See <doc:CloudKitSync> for more information.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  public final class SyncEngine: Observable, Sendable {
    package let userDatabase: UserDatabase
    package let logger: Logger
    package let metadatabase: any DatabaseWriter
    package let tables: [any SynchronizableTable]
    package let privateTables: [any SynchronizableTable]
    let tablesByName: [String: any SynchronizableTable]
    package let tablesByOrder: [String: Int]
    let foreignKeysByTableName: [String: [ForeignKey]]
    package let syncEngines = LockIsolated<SyncEngines>(SyncEngines())
    package let encryptsScalarFields: Bool
    package let defaultZone: CKRecordZone
    package let delegate: (any SyncEngineDelegate)?
    let defaultSyncEngines:
      @Sendable (any DatabaseReader, SyncEngine)
        -> (private: any SyncEngineProtocol, shared: any SyncEngineProtocol)
    package let container: any CloudContainer
    let dataManager = Dependency(\.dataManager)
    let uuid = Dependency(\.uuid)
    private let observationRegistrar = ObservationRegistrar()
    private let notificationsObserver = LockIsolated<(any NSObjectProtocol)?>(nil)
    private let pendingRecordZoneChangesObserver =
      LockIsolated<PendingRecordZoneChangesObserver?>(nil)
    private let hasUncommittedPendingRecordZoneChanges = LockIsolated(false)
    private let activityCounts = LockIsolated(ActivityCounts())
    private let startTask = LockIsolated<Task<Void, Never>?>(nil)
    private let quotaExceeded = LockIsolated([CKDatabase.Scope.private: false, .shared: false])
    #if DEBUG && canImport(DeveloperToolsSupport)
      private let previewTimerTask = LockIsolated<Task<Void, Never>?>(nil)
    #endif

    /// The error message used when a write occurs to a record for which the current user does not
    /// have permission.
    ///
    /// This error is thrown from any database write to a row for which the current user does
    /// not have permissions to write, as determined by its `CKShare` (if applicable). To catch
    /// this error try casting it to `DatabaseError` and checking its message:
    ///
    /// ```swift
    /// do {
    ///   try await database.write { db in
    ///     Reminder.find(id)
    ///       .update { $0.title = "Personal" }
    ///       .execute(db)
    ///   }
    /// } catch let error as DatabaseError where error.message == SyncEngine.writePermissionError {
    ///   // User does not have permission to write to this record.
    /// }
    /// ```
    public static let writePermissionError =
      "co.pointfree.SQLiteData.CloudKit.write-permission-error"
    public static let invalidRecordNameError =
      "co.pointfree.SQLiteData.CloudKit.invalid-record-name-error"

    /// Initialize a sync engine.
    ///
    /// - Parameters:
    ///   - database: The database to synchronize to CloudKit.
    ///   - tables: A list of tables that you want to synchronize _and_ that you want to be
    ///     shareable with other users on CloudKit.
    ///   - privateTables: A list of tables that you want to synchronize to CloudKit but that
    ///     you do not want to be shareable with other users.
    ///   - containerIdentifier: The container identifier in CloudKit to synchronize to. If omitted
    ///     the container will be determined from the entitlements of your app.
    ///   - defaultZone: The zone for all records to be stored in.
    ///   - encryptsScalarFields: Whether synchronized scalar fields use CloudKit's additional
    ///     field encryption. Defaults to `true`. Choose before creating the CloudKit schema;
    ///     do not change this setting for existing record types. Assets and sync metadata are
    ///     unaffected.
    ///   - startImmediately: Determines if the sync engine starts right away or requires an
    ///     explicit call to ``start()``. By default this argument is `true`.
    ///   - delegate: A delegate object that can be notified of events and override default sync
    ///     engine behavior.
    ///   - logger: The logger used to log events in the sync engine. By default a `.disabled`
    ///     logger is used, which means logs are not printed.
    public convenience init<
      each T1: PrimaryKeyedTable & _SendableMetatype,
      each T2: PrimaryKeyedTable & _SendableMetatype
    >(
      for database: any DatabaseWriter,
      tables: repeat (each T1).Type,
      privateTables: repeat (each T2).Type,
      containerIdentifier: String? = nil,
      defaultZone: CKRecordZone = CKRecordZone(zoneName: "co.pointfree.SQLiteData.defaultZone"),
      encryptsScalarFields: Bool = true,
      startImmediately: Bool? = nil,
      delegate: (any SyncEngineDelegate)? = nil,
      logger: Logger = isTesting
        ? Logger(.disabled) : Logger(subsystem: "SQLiteData", category: "CloudKit")
    ) throws
    where
      repeat (each T1).PrimaryKey.QueryOutput: IdentifierStringConvertible,
      repeat (each T1).TableColumns.PrimaryColumn: WritableTableColumnExpression,
      repeat (each T2).PrimaryKey.QueryOutput: IdentifierStringConvertible,
      repeat (each T2).TableColumns.PrimaryColumn: WritableTableColumnExpression
    {
      @Dependency(\.context) var context
      let containerIdentifier =
        containerIdentifier
        ?? ModelConfiguration(groupContainer: .automatic).cloudKitContainerIdentifier
        ?? (context != .live ? "container" : nil)
      var allTables: [any SynchronizableTable] = []
      var allPrivateTables: [any SynchronizableTable] = []
      for table in repeat each tables {
        allTables.append(SynchronizedTable(for: table))
      }
      for privateTable in repeat each privateTables {
        allPrivateTables.append(SynchronizedTable(for: privateTable))
      }
      let userDatabase = UserDatabase(database: database)

      guard context == .live
      else {
        let privateDatabase = MockCloudDatabase(databaseScope: .private)
        let sharedDatabase = MockCloudDatabase(databaseScope: .shared)
        let container = MockCloudContainer(
          containerIdentifier: containerIdentifier ?? "iCloud.co.pointfree.SQLiteData.Tests",
          privateCloudDatabase: privateDatabase,
          sharedCloudDatabase: sharedDatabase
        )
        privateDatabase.set(container: container)
        sharedDatabase.set(container: container)
        try self.init(
          container: container,
          defaultZone: defaultZone,
          defaultSyncEngines: { _, syncEngine in
            (
              private: MockSyncEngine(
                database: privateDatabase,
                parentSyncEngine: syncEngine,
                state: MockSyncEngineState()
              ),
              shared: MockSyncEngine(
                database: sharedDatabase,
                parentSyncEngine: syncEngine,
                state: MockSyncEngineState()
              )
            )
          },
          userDatabase: userDatabase,
          logger: logger,
          delegate: delegate,
          tables: allTables,
          privateTables: allPrivateTables,
          encryptsScalarFields: encryptsScalarFields
        )
        try setUpSyncEngine()
        if startImmediately ?? !isTesting {
          _ = try start()
        }
        return
      }

      guard let containerIdentifier else {
        throw SchemaError.noCloudKitContainer
      }

      let container = CKContainer(identifier: containerIdentifier)
      try self.init(
        container: container,
        defaultZone: defaultZone,
        defaultSyncEngines: { metadatabase, syncEngine in
          (
            private: CKSyncEngine(
              CKSyncEngine.Configuration(
                database: container.privateCloudDatabase,
                stateSerialization: try? metadatabase.read { db in
                  try StateSerialization
                    .find(#bind(.private))
                    .select(\.data)
                    .fetchOne(db)
                },
                delegate: syncEngine
              )
            ),
            shared: CKSyncEngine(
              CKSyncEngine.Configuration(
                database: container.sharedCloudDatabase,
                stateSerialization: try? metadatabase.read { db in
                  try StateSerialization
                    .find(#bind(.shared))
                    .select(\.data)
                    .fetchOne(db)
                },
                delegate: syncEngine
              )
            )
          )
        },
        userDatabase: userDatabase,
        logger: logger,
        delegate: delegate,
        tables: allTables,
        privateTables: allPrivateTables,
        encryptsScalarFields: encryptsScalarFields
      )
      try setUpSyncEngine()
      if startImmediately ?? !isTesting {
        _ = try start()
      }
    }

    package init(
      container: any CloudContainer,
      defaultZone: CKRecordZone,
      defaultSyncEngines:
        @escaping @Sendable (
          any DatabaseReader,
          SyncEngine
        ) -> (private: any SyncEngineProtocol, shared: any SyncEngineProtocol),
      userDatabase: UserDatabase,
      logger: Logger,
      delegate: (any SyncEngineDelegate)?,
      tables: [any SynchronizableTable],
      privateTables: [any SynchronizableTable] = [],
      encryptsScalarFields: Bool = true
    ) throws {
      let allTables = OrderedSet((tables + privateTables).map(HashableSynchronizedTable.init))
        .map(\.type)
      self.tables = allTables
      self.privateTables = privateTables
      self.encryptsScalarFields = encryptsScalarFields
      self.delegate = delegate

      let foreignKeysByTableName = Dictionary(
        uniqueKeysWithValues: try userDatabase.read { db in
          try allTables.map { table -> (String, [ForeignKey]) in
            func open<T>(
              _: some SynchronizableTable<T>
            ) throws -> (String, [ForeignKey]) {
              (
                T.tableName,
                try PragmaForeignKeyList<T>
                  .join(PragmaTableInfo<T>.all) { $0.from.eq($1.name) }
                  .select {
                    ForeignKey.Columns(
                      table: $0.table,
                      from: $0.from,
                      to: $0.to,
                      onUpdate: $0.onUpdate,
                      onDelete: $0.onDelete,
                      isNotNull: $1.isNotNull
                    )
                  }
                  .fetchAll(db)
              )
            }
            return try open(table)
          }
        }
      )
      self.container = container
      self.defaultZone = defaultZone
      self.defaultSyncEngines = defaultSyncEngines
      self.userDatabase = userDatabase
      self.logger = logger
      self.metadatabase = try defaultMetadatabase(
        logger: logger,
        url: try URL.metadatabase(
          databasePath: userDatabase.path,
          containerIdentifier: container.containerIdentifier
        ),
        configuration: userDatabase.configuration
      )
      self.tablesByName = Dictionary(
        uniqueKeysWithValues: self.tables.map { ($0.base.tableName, $0) }
      )
      self.foreignKeysByTableName = foreignKeysByTableName
      tablesByOrder = try SQLiteData.tablesByOrder(
        userDatabase: userDatabase,
        tables: allTables,
        tablesByName: tablesByName
      )
      #if os(iOS)
        @Dependency(\.defaultNotificationCenter) var defaultNotificationCenter
        notificationsObserver.withValue {
          $0 = defaultNotificationCenter.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: nil
          ) { [syncEngines] _ in
            _ = Task { @MainActor in
              let taskIdentifier = UIApplication.shared.beginBackgroundTask()
              defer { UIApplication.shared.endBackgroundTask(taskIdentifier) }
              let (privateSyncEngine, sharedSyncEngine) = syncEngines.withValue {
                ($0.private, $0.shared)
              }
              try await privateSyncEngine?.sendChanges(CKSyncEngine.SendChangesOptions())
              try await sharedSyncEngine?.sendChanges(CKSyncEngine.SendChangesOptions())
            }
          }
        }
      #endif
      try validateSchema()
    }

    deinit {
      notificationsObserver.withValue {
        guard let observer = $0
        else { return }
        NotificationCenter.default.removeObserver(observer)
      }
    }

    nonisolated package func setUpSyncEngine() throws {
      try userDatabase.write { db in
        try setUpSyncEngine(writableDB: db)
      }
    }

    nonisolated package func setUpSyncEngine(writableDB db: Database) throws {
      let attachedMetadatabasePath: String? =
        try PragmaDatabaseList
        .where { $0.name.eq(String.sqliteDataCloudKitSchemaName) }
        .select(\.file)
        .fetchOne(db)
      if let attachedMetadatabasePath {
        let metadatabaseName =
          metadatabase.path.isEmpty
          ? try URL.metadatabase(
            databasePath: "",
            containerIdentifier: self.container.containerIdentifier
          )
          .lastPathComponent
          : URL(filePath: metadatabase.path).lastPathComponent
        let attachedMetadatabaseName =
          URL(string: attachedMetadatabasePath)?.lastPathComponent ?? ""
        @Dependency(\.context) var context
        if metadatabaseName != attachedMetadatabaseName
          && !(context == .preview && attachedMetadatabaseName.isEmpty)
        {
          throw SchemaError(
            reason: .metadatabaseMismatch(
              attachedPath: attachedMetadatabasePath,
              syncEngineConfiguredPath: metadatabase.path
            ),
            debugDescription: """
              Metadatabase attached in 'prepareDatabase' does not match metadatabase prepared in \
              'SyncEngine.init'. Are different CloudKit container identifiers being provided?
              """
          )
        }
      } else {
        try #sql(
          """
          ATTACH DATABASE \(bind: metadatabase.path) AS \(quote: .sqliteDataCloudKitSchemaName)
          """
        )
        .execute(db)
      }
      db.add(function: $currentTime)
      db.add(function: SyncEngine.$isSynchronizing)
      db.add(function: $didUpdate)
      db.add(function: $didDelete)
      db.add(function: $hasPermission)
      db.add(function: $currentZoneName)
      db.add(function: $currentOwnerName)

      let pendingRecordZoneChangesObserver = PendingRecordZoneChangesObserver(syncEngine: self)
      db.add(transactionObserver: pendingRecordZoneChangesObserver, extent: .observerLifetime)
      self.pendingRecordZoneChangesObserver.withValue { $0 = pendingRecordZoneChangesObserver }

      for trigger in SyncMetadata.callbackTriggers(for: self) {
        try trigger.execute(db)
      }

      for table in tables {
        try table.base.createTriggers(
          foreignKeysByTableName: foreignKeysByTableName,
          tablesByName: tablesByName,
          defaultZone: defaultZone,
          privateTables: privateTables,
          db: db
        )
      }
    }

    /// Re-queues every record CloudKit has never accepted, and describes what
    /// it re-queued.
    ///
    /// A record whose metadata carries no last-known server record has never
    /// been accepted by CloudKit. Normally something is already queued to send
    /// it. When nothing is — because a pending change was dropped, or a save
    /// failed with an error the engine does not retry — the row is stranded:
    /// the pending set is the only thing a later launch replays, so nothing
    /// will ever send it, and locally it looks indistinguishable from a record
    /// that synced long ago.
    ///
    /// This runs automatically on sign-in, where "no server record" can only
    /// mean "never had the chance". It is deliberately **not** automatic at
    /// other times, because that same condition also covers records a save
    /// attempt already failed on, and the engine cannot tell a server that
    /// refused a record from a network that dropped it. Retrying the first on
    /// every launch is a loop that never converges. Call this when something
    /// has established that upload has genuinely stalled — an idle engine with
    /// work outstanding — rather than on a timer.
    ///
    /// Rows awaiting a delete of their own are left alone, and counted
    /// separately in the report.
    ///
    /// The returned ``SyncEngine/UnacceptedRecordsReport`` names the records by
    /// type, so a caller can log what was retried and compare it against what
    /// later lands. The library logs the same summary.
    @discardableResult
    public func retryRecordsNeverAcceptedByCloudKit() async throws -> UnacceptedRecordsReport {
      try await enqueueRecordsNeverAcceptedByCloudKit()
    }

    /// Starts the sync engine if it is stopped.
    ///
    /// When a sync engine is started it will upload all data stored locally that has not yet
    /// been synchronized to CloudKit, and will download all changes from CloudKit since the
    /// last time it synchronized.
    ///
    /// > Note: By default, sync engines start syncing when initialized.
    public func start() async throws {
      try await start().value
    }

    /// Determines if the sync engine is currently sending local changes to the CloudKit server.
    ///
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isSendingChanges: Bool {
      sendingChangesCount > 0
    }

    /// Determines if the sync engine is currently processing changes being sent to the device
    /// from CloudKit.
    ///
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isFetchingChanges: Bool {
      fetchingChangesCount > 0
    }

    /// Determines if the sync engine is currently sending or receiving changes from CloudKit.
    ///
    /// This value is true if either of ``isSendingChanges`` or ``isFetchingChanges`` is true.
    /// It is an observable value, which means if it is accessed in a SwiftUI view, or some other
    /// observable context, then the view will automatically re-render when the value changes. As
    /// such, it can be useful for displaying a progress view to indicate that work is currently
    /// being done to synchronize changes.
    public var isSynchronizing: Bool {
      isSendingChanges || isFetchingChanges
    }

    /// Stops the sync engine if it is running.
    ///
    /// All edits made after stopping the sync engine will not be synchronized to CloudKit.
    /// You must start the sync engine again using ``start()`` to synchronize the changes.
    public func stop() {
      guard isRunning else { return }
      #if DEBUG && canImport(DeveloperToolsSupport)
        previewTimerTask.withValue {
          $0?.cancel()
          $0 = nil
        }
      #endif
      observationRegistrar.withMutation(of: self, keyPath: \.isRunning) {
        syncEngines.withValue {
          $0 = SyncEngines()
        }
      }
    }

    /// Determines if the sync engine is currently running or not.
    public var isRunning: Bool {
      observationRegistrar.access(self, keyPath: \.isRunning)
      return syncEngines.withValue {
        $0.isRunning
      }
    }

    private func start() throws -> Task<Void, Never> {
      guard !isRunning else { return Task {} }
      observationRegistrar.withMutation(of: self, keyPath: \.isRunning) {
        syncEngines.withValue {
          let (privateSyncEngine, sharedSyncEngine) = defaultSyncEngines(metadatabase, self)
          $0 = SyncEngines(
            private: privateSyncEngine,
            shared: sharedSyncEngine
          )
        }
      }

      let previousRecordTypes = try metadatabase.read { db in
        try RecordType.all.fetchAll(db)
      }
      let currentRecordTypes = try userDatabase.read { db in
        let namesAndSchemas =
          try SQLiteSchema
          .where {
            $0.type.eq(#bind(.table))
              && $0.tableName.in(tables.map { $0.base.tableName })
          }
          .fetchAll(db)
        return try namesAndSchemas.compactMap { schema -> RecordType? in
          guard let sql = schema.sql, let table = tablesByName[schema.name]
          else { return nil }
          func open<T>(_: some SynchronizableTable<T>) throws -> RecordType {
            try RecordType(
              tableName: schema.name,
              schema: sql,
              tableInfo: Set(
                PragmaTableInfo<T>
                  .select {
                    TableInfo.Columns(
                      defaultValue: $0.defaultValue,
                      isPrimaryKey: $0.isPrimaryKey,
                      name: $0.name,
                      isNotNull: $0.isNotNull,
                      type: $0.type
                    )
                  }
                  .fetchAll(db)
              )
            )
          }
          return try open(table)
        }
      }
      let previousRecordTypeByTableName = Dictionary(
        uniqueKeysWithValues: previousRecordTypes.map {
          ($0.tableName, $0)
        }
      )
      let currentRecordTypeByTableName = Dictionary(
        uniqueKeysWithValues: currentRecordTypes.map {
          ($0.tableName, $0)
        }
      )

      #if DEBUG && canImport(DeveloperToolsSupport)
        @Dependency(\.context) var context
        @Dependency(\.continuousClock) var clock
        if context == .preview {
          previewTimerTask.withValue {
            $0?.cancel()
            $0 = Task { @Sendable [weak self] in
              await withErrorReporting {
                while true {
                  guard let self else { break }
                  try await clock.sleep(for: .seconds(1))
                  try await self.syncChanges()
                }
              }
            }
          }
        }
      #endif
      let startTask = Task<Void, Never> {
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          guard try await container.accountStatus() == .available
          else { return }
          syncEngines.withValue {
            $0.private?.state.add(pendingDatabaseChanges: [.saveZone(defaultZone)])
          }
          try await uploadRecordsToCloudKit(
            previousRecordTypeByTableName: previousRecordTypeByTableName,
            currentRecordTypeByTableName: currentRecordTypeByTableName
          )
          try await updateLocalFromSchemaChange(
            previousRecordTypeByTableName: previousRecordTypeByTableName,
            currentRecordTypeByTableName: currentRecordTypeByTableName
          )
          try await cacheUserTables(recordTypes: currentRecordTypes)
        }
      }
      self.startTask.withValue {
        $0?.cancel()
        $0 = startTask
      }
      return startTask
    }

    /// Fetches pending remote changes from the server.
    ///
    /// Use this method to ensure the sync engine immediately fetches all pending remote changes
    /// before your app continues. This isn't necessary in normal use, as the engine automatically
    /// syncs your app's records. It is useful, however, in scenarios where you require more control
    /// over sync, such as pull-to-refresh.
    ///
    /// - Parameter options: The options to use when fetching changes.
    public func fetchChanges(
      _ options: CKSyncEngine.FetchChangesOptions = CKSyncEngine.FetchChangesOptions()
    ) async throws {
      await startTask.withValue(\.self)?.value
      let (privateSyncEngine, sharedSyncEngine) = syncEngines.withValue {
        ($0.private, $0.shared)
      }
      guard let privateSyncEngine, let sharedSyncEngine
      else { return }
      async let `private`: Void = privateSyncEngine.fetchChanges(options)
      async let shared: Void = sharedSyncEngine.fetchChanges(options)
      _ = try await (`private`, shared)
    }

    /// Sends pending local changes to the server.
    ///
    /// Use this method to ensure the sync engine sends all pending local changes to the server
    /// before your app continues. This isn't necessary in normal use, as the engine automatically
    /// syncs your app's records. It is useful, however, in scenarios where you require greater
    /// control over sync, such as a "Backup now" button.
    ///
    /// - Parameter options: The options to use when sending changes.
    public func sendChanges(
      _ options: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions()
    ) async throws {
      await startTask.withValue(\.self)?.value
      let (privateSyncEngine, sharedSyncEngine) = syncEngines.withValue {
        ($0.private, $0.shared)
      }
      guard let privateSyncEngine, let sharedSyncEngine
      else { return }
      privateSyncEngine.state.hasPendingUntrackedChanges = true
      sharedSyncEngine.state.hasPendingUntrackedChanges = true
      defer {
        privateSyncEngine.state.hasPendingUntrackedChanges = false
        sharedSyncEngine.state.hasPendingUntrackedChanges = false
      }
      async let `private`: Void = privateSyncEngine.sendChanges(options)
      async let shared: Void = sharedSyncEngine.sendChanges(options)
      _ = try await (`private`, shared)
    }

    /// Synchronizes local and remote pending changes.
    ///
    /// Use this method to ensure the sync engine immediately fetches all pending remote changes
    /// _and_ sends all pending local changes to the server. This isn't necessary in normal use,
    /// as the engine automatically syncs your app's records. It is useful, however, in scenarios
    /// where you require greater control over sync.
    ///
    /// - Parameters:
    ///   - fetchOptions: The options to use when fetching changes.
    ///   - sendOptions: The options to use when sending changes.
    public func syncChanges(
      fetchOptions: CKSyncEngine.FetchChangesOptions = CKSyncEngine.FetchChangesOptions(),
      sendOptions: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions()
    ) async throws {
      try await sendChanges(sendOptions)
      try await fetchChanges(fetchOptions)
    }

    private func cacheUserTables(recordTypes: [RecordType]) async throws {
      try await userDatabase.write { db in
        try RecordType
          .upsert { recordTypes.map { RecordType.Draft($0) } }
          .execute(db)
      }
    }

    private func uploadRecordsToCloudKit(
      previousRecordTypeByTableName: [String: RecordType],
      currentRecordTypeByTableName: [String: RecordType]
    ) async throws {
      try await enqueueLocallyPendingChanges()
      try await userDatabase.write { db in
        let newTableNames = currentRecordTypeByTableName.keys.filter { tableName in
          previousRecordTypeByTableName[tableName] == nil
        }

        try $_isSynchronizingChanges.withValue(false) {
          for tableName in newTableNames {
            try self.uploadRecordsToCloudKit(tableName: tableName, db: db)
          }
        }
      }
    }

    private func enqueueLocallyPendingChanges(scope: CKDatabase.Scope? = nil) async throws {
      let pendingRecordZoneChanges = try await userDatabase.write { db in
        try takePendingRecordZoneChanges(scope: scope, db: db)
      }
      addToSyncEngines(pendingRecordZoneChanges: pendingRecordZoneChanges)
    }

    private func takePendingRecordZoneChanges(
      scope: CKDatabase.Scope?,
      db: Database
    ) throws -> [CKSyncEngine.PendingRecordZoneChange] {
      let scopedPendingRecordZoneChanges = PendingRecordZoneChange.where {
        $0.databaseScope.is(#bind(scope))
          .or(#bind(scope, as: CKDatabase.Scope?.RawRepresentation.self).is(nil))
      }
      let changes =
        try scopedPendingRecordZoneChanges
        .order { _ in #sql("rowid") }
        .select(\.pendingRecordZoneChange)
        .fetchAll(db)
      try scopedPendingRecordZoneChanges.delete().execute(db)
      return changes
    }

    private func addToSyncEngines(
      pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange]
    ) {
      guard !pendingRecordZoneChanges.isEmpty
      else { return }
      let changesByScope = [CKDatabase.Scope?: _](grouping: pendingRecordZoneChanges) {
        switch $0 {
        case .deleteRecord(let recordID), .saveRecord(let recordID):
          recordID.zoneID.ownerName == CKCurrentUserDefaultName
            ? CKDatabase.Scope.private
            : .shared
        @unknown default:
          nil
        }
      }
      syncEngines.withValue {
        $0.private?.state.add(pendingRecordZoneChanges: changesByScope[.private] ?? [])
        $0.shared?.state.add(pendingRecordZoneChanges: changesByScope[.shared] ?? [])
      }
    }

    private func savePendingRecordZoneChanges(
      _ changes: [CKSyncEngine.PendingRecordZoneChange]
    ) {
      guard !changes.isEmpty
      else { return }
      withErrorReporting(.sqliteDataCloudKitFailure) {
        try userDatabase.unsafeReentrantWrite { db in
          try PendingRecordZoneChange
            .insert {
              for change in changes {
                PendingRecordZoneChange(
                  change,
                  databaseScope: change.id?.zoneID.databaseScope
                )
              }
            }
            .execute(db)
        }
        hasUncommittedPendingRecordZoneChanges.withValue { $0 = true }
      }
    }

    fileprivate func databaseDidCommit(db: Database) {
      let hasPendingRecordZoneChanges = hasUncommittedPendingRecordZoneChanges.withValue {
        hasUncommittedPendingRecordZoneChanges in
        defer { hasUncommittedPendingRecordZoneChanges = false }
        return hasUncommittedPendingRecordZoneChanges
      }
      guard hasPendingRecordZoneChanges, isRunning
      else { return }
      withErrorReporting(.sqliteDataCloudKitFailure) {
        let pendingRecordZoneChanges = try $_isSynchronizingChanges.withValue(true) {
          try takePendingRecordZoneChanges(scope: nil, db: db)
        }
        addToSyncEngines(pendingRecordZoneChanges: pendingRecordZoneChanges)
      }
    }

    fileprivate func databaseDidRollback() {
      hasUncommittedPendingRecordZoneChanges.withValue { $0 = false }
    }

    /// Re-queues every record whose metadata says CloudKit has no server
    /// record for it.
    ///
    /// Cheap, SQL-only, and correct at sign-in, where nothing local has had a
    /// chance to upload yet. It is *not* the same set as
    /// ``enqueueRecordsNeverAcceptedByCloudKit`` — see there.
    private func enqueueUnknownRecordsForCloudKit() async throws {
      try await userDatabase.write { db in
        try $_isSynchronizingChanges.withValue(false) {
          try SyncMetadata
            .where { !$0.hasLastKnownServerRecord && !$0._isDeleted }
            .update { $0.recordPrimaryKey = $0.recordPrimaryKey }
            .execute(db)
        }
      }
    }

    /// Re-queues every record CloudKit has never *accepted*.
    ///
    /// Acceptance is the change tag CloudKit issues, not the presence of a
    /// stashed record, and the difference is the whole point of this method.
    /// `hasLastKnownServerRecord` is the cheap SQL test and it is the wrong
    /// one: a stashed record with no change tag is a record the server never
    /// took. Which of the two sets a stalled store actually contains has been
    /// read both ways from the same evidence, so this targets the superset —
    /// the exact complement of "done" as callers count it — and is therefore
    /// right under either reading.
    ///
    /// Acceptance is not expressible in SQL, hence the fetch-then-filter, and
    /// it reads `_lastKnownServerRecordAllFields` rather than
    /// `lastKnownServerRecord`: the all-fields archive is the one that
    /// survives a round trip through `MockCloudDatabase`, which cannot set a
    /// real change tag.
    ///
    /// The touch is on `SyncMetadata`, not on the user's row, so no
    /// `userModificationTime` moves and a re-queued record cannot win a future
    /// field-level conflict against a genuine edit.
    private func enqueueRecordsNeverAcceptedByCloudKit() async throws
      -> UnacceptedRecordsReport
    {
      let rows = try await metadatabase.read { db in
        try SyncMetadata
          .select { ($0.recordName, $0.recordType, $0._isDeleted, $0._lastKnownServerRecordAllFields)
          }
          .fetchAll(db)
      }
      var recordNamesByRecordType: [String: [String]] = [:]
      var skippedSoftDeletedCount = 0
      for (recordName, recordType, isDeleted, allFields) in rows {
        guard allFields?.wasAcceptedByServer != true
        else { continue }
        if isDeleted {
          // Soft-deleted rows are skipped. A touch leaves `_isDeleted`
          // unchanged, which is the condition on the metadata update trigger,
          // so it fires `didUpdate` and queues a save for a record the user
          // deleted. That save resurrects nothing — both triggers that set
          // `_isDeleted` fire when the row leaves under that primary key, so
          // the batch finds no local row and drops the change — but it is a
          // wasted change and a "Missing record" warning per deleted row, in
          // the log this repair exists to make readable.
          skippedSoftDeletedCount += 1
        } else {
          recordNamesByRecordType[recordType, default: []].append(recordName)
        }
      }
      let report = UnacceptedRecordsReport(
        recordNamesByRecordType: recordNamesByRecordType,
        skippedSoftDeletedCount: skippedSoftDeletedCount
      )
      guard !report.isEmpty
      else {
        logger.info(
          """
          retryRecordsNeverAcceptedByCloudKit: \(report.logDescription, privacy: .public)
          """
        )
        return report
      }

      logger.error(
        """
        retryRecordsNeverAcceptedByCloudKit: \(report.logDescription, privacy: .public)
        """
      )
      let recordNames = recordNamesByRecordType.values.flatMap { $0 }

      // Counted off `CKSyncEngine.State`, not off the `PendingRecordZoneChange`
      // table.
      //
      // Those are two different queues and only one of them is the answer
      // here. `didUpdate` writes to the table only when the engine is
      // *stopped* — it is the durable spool `enqueueLocallyPendingChanges()`
      // replays at start. While the engine is running, which is always the
      // case during a repair, it calls `state.add(pendingRecordZoneChanges:)`
      // instead, and that is also what `nextRecordZoneChangeBatch` consumes.
      //
      // Reading the table here returns 0 before and 0 after whether or not
      // the repair enqueued anything, which is worse than no instrumentation:
      // it looks like a definitive negative result.
      func statePendingCount() -> Int {
        syncEngines.withValue { engines in
          (engines.private?.state.pendingRecordZoneChanges.count ?? 0)
            + (engines.shared?.state.pendingRecordZoneChanges.count ?? 0)
        }
      }
      let pendingBefore = statePendingCount()

      let rowsUpdated = try await userDatabase.write { db -> Int in
        var updated = 0
        try $_isSynchronizingChanges.withValue(false) {
          // Chunked: a stalled migration can strand thousands of rows, and
          // SQLite has a ceiling on bound parameters per statement.
          let chunkSize = 500
          for start in stride(from: 0, to: recordNames.count, by: chunkSize) {
            let chunk = Array(recordNames[start..<min(start + chunkSize, recordNames.count)])
            try SyncMetadata
              .where { $0.recordName.in(chunk) }
              .update { $0.recordPrimaryKey = $0.recordPrimaryKey }
              .execute(db)
            updated += db.changesCount
          }
        }
        return updated
      }

      // Rows the UPDATE actually matched, not the number of names handed to
      // it. A `WHERE recordName IN (...)` that matches nothing and one that
      // matches everything produce the same report otherwise, and the report
      // is what a stuck migration is read from.
      //
      // Seen in the field: all 76 areas and 63 projects refused once for rate
      // limiting, and thereafter present in no batch at all — not in
      // `nextRecordZoneChangeBatch`, not in `sentRecordZoneChanges` — while
      // this repair reported them as re-queued on every launch. Every child
      // of those parents then failed `referenceViolation` indefinitely,
      // because the parent record it names is not on the server.
      let pendingAfter = statePendingCount()
      logger.info(
        """
        retryRecordsNeverAcceptedByCloudKit: \(recordNames.count, privacy: .public) name(s) -> \
        \(rowsUpdated, privacy: .public) row(s) updated; \
        state pending \(pendingBefore, privacy: .public) -> \(pendingAfter, privacy: .public)
        """
      )
      return report
    }

    private func uploadRecordsToCloudKit<T>(
      table: some SynchronizableTable<T>,
      db: Database
    ) throws {
      // try T.update { $0.primaryKey = $0.primaryKey }.execute(db)
      try #sql(
        """
        UPDATE \(T.self) SET \(quote: T.primaryKey.name) = \(quote: T.primaryKey.name)
        """
      )
      .execute(db)
    }

    private func uploadRecordsToCloudKit(tableName: String, db: Database) throws {
      guard let table = self.tablesByName[tableName]
      else { return }
      func open<T>(_ table: some SynchronizableTable<T>) throws {
        try uploadRecordsToCloudKit(table: table, db: db)
      }
      try open(table)
    }

    private func updateLocalFromSchemaChange(
      previousRecordTypeByTableName: [String: RecordType],
      currentRecordTypeByTableName: [String: RecordType]
    ) async throws {
      let tablesWithChangedSchemas = currentRecordTypeByTableName.filter { tableName, recordType in
        previousRecordTypeByTableName[tableName]?.schema != recordType.schema
      }

      for (tableName, currentRecordType) in tablesWithChangedSchemas {
        guard let table = tablesByName[tableName]
        else { continue }
        func open<T>(_ table: some SynchronizableTable<T>) async throws {
          let previousRecordType = previousRecordTypeByTableName[tableName]
          let changedColumns = currentRecordType.tableInfo.subtracting(
            previousRecordType?.tableInfo ?? []
          )
          .map(\.name)
          let lastKnownServerRecords = try await metadatabase.read { db in
            try SyncMetadata
              .where { $0.recordType.eq(tableName) }
              .select(\._lastKnownServerRecordAllFields)
              .fetchAll(db)
          }
          var refreshedRecords: [CKRecord.ID: CKRecord] = [:]
          let recordIDsByDatabaseScope = Dictionary(
            grouping: lastKnownServerRecords.compactMap { record -> CKRecord.ID? in
              guard
                let record,
                changedColumns.contains(where: {
                  $0 != T.primaryKey.name && record.hasSet(key: $0) && record[$0] is CKAsset
                })
              else { return nil }
              return record.recordID
            },
            by: {
              $0.zoneID.ownerName == CKCurrentUserDefaultName ? CKDatabase.Scope.private : .shared
            }
          )
          for (scope, recordIDs) in recordIDsByDatabaseScope {
            try await container.database(for: scope).records(for: recordIDs) { results in
              for (recordID, result) in results {
                refreshedRecords[recordID] = try result.get()
              }
            }
          }
          for case .some(let lastKnownServerRecord) in lastKnownServerRecords {
            let query = updateQuery(
              for: table,
              record: refreshedRecords[lastKnownServerRecord.recordID] ?? lastKnownServerRecord,
              columnNames: T.TableColumns.writableColumns.map(\.name),
              changedColumnNames: changedColumns
            )
            try await userDatabase.write { db in
              try #sql(query).execute(db)
            }
          }
        }
        try await open(table)
      }
    }

    package func tearDownSyncEngine() throws {
      try userDatabase.write { db in
        for table in tables.reversed() {
          try table.base
            .dropTriggers(defaultZone: defaultZone, privateTables: privateTables, db: db)
        }
        for trigger in SyncMetadata.callbackTriggers(for: self).reversed() {
          try trigger.drop().execute(db)
        }
        let pendingRecordZoneChangesObserver = pendingRecordZoneChangesObserver.withValue {
          pendingRecordZoneChangesObserver in
          defer { pendingRecordZoneChangesObserver = nil }
          return pendingRecordZoneChangesObserver
        }
        if let pendingRecordZoneChangesObserver {
          db.remove(transactionObserver: pendingRecordZoneChangesObserver)
        }
      }
      try metadatabase.erase()
      try migrate(metadatabase: metadatabase)
    }

    /// Deletes synchronized data locally on device and restarts the sync engine.
    ///
    /// This method is called automatically by the sync engine when it detects the device's iCloud
    /// account has logged out or changed. To customize this behavior, provide a
    /// ``SyncEngineDelegate`` to the sync engine and implement
    /// ``SyncEngineDelegate/syncEngine(_:accountChanged:)``.
    ///
    /// > Important: It is only appropriate to call this method when the device's iCloud account
    /// > logs out or changes.
    public func deleteLocalData() async throws {
      stop()
      try tearDownSyncEngine()
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          for table in tables {
            func open<T>(_: some SynchronizableTable<T>) {
              withErrorReporting(.sqliteDataCloudKitFailure) {
                try T.delete().execute(db)
              }
            }
            open(table)
          }
          try setUpSyncEngine(writableDB: db)
        }
      }
      try await start()
    }

    @DatabaseFunction(
      "sqlitedata_icloud_didUpdate",
      as: ((
        String,
        String,
        String,
        String,
        String,
        [String]?.JSONRepresentation
      ) -> Void).self
    )
    func didUpdate(
      recordName: String,
      zoneName: String,
      ownerName: String,
      oldZoneName: String,
      oldOwnerName: String,
      descendantRecordNames: [String]?
    ) {
      var oldChanges: [CKSyncEngine.PendingRecordZoneChange] = []
      var newChanges: [CKSyncEngine.PendingRecordZoneChange] = []

      let oldZoneID = CKRecordZone.ID(zoneName: oldZoneName, ownerName: oldOwnerName)
      let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)

      if oldZoneID != zoneID {
        oldChanges.append(.deleteRecord(CKRecord.ID(recordName: recordName, zoneID: oldZoneID)))
        for descendantRecordName in descendantRecordNames ?? [] {
          oldChanges.append(
            .deleteRecord(CKRecord.ID(recordName: descendantRecordName, zoneID: oldZoneID))
          )
        }
        newChanges.append(.saveRecord(CKRecord.ID(recordName: recordName, zoneID: zoneID)))
        for descendantRecordName in descendantRecordNames ?? [] {
          newChanges.append(
            .saveRecord(CKRecord.ID(recordName: descendantRecordName, zoneID: zoneID))
          )
        }
      } else {
        newChanges.append(
          .saveRecord(CKRecord.ID(recordName: recordName, zoneID: zoneID))
        )
      }

      savePendingRecordZoneChanges(oldChanges + newChanges)
    }

    @DatabaseFunction(
      "sqlitedata_icloud_didDelete",
      as: ((String, CKRecord?.SystemFieldsRepresentation, CKShare?.SystemFieldsRepresentation)
        -> Void).self
    )
    func didDelete(recordName: String, record: CKRecord?, share: CKShare?) {
      let zoneID = record?.recordID.zoneID ?? defaultZone.zoneID
      var changes: [CKSyncEngine.PendingRecordZoneChange] = [
        .deleteRecord(
          CKRecord.ID(
            recordName: recordName,
            zoneID: zoneID
          )
        )
      ]
      if let share {
        changes.append(.deleteRecord(share.recordID))
      }
      savePendingRecordZoneChanges(changes)
    }

    package func acceptShare(metadata: ShareMetadata) async throws {
      guard let rootRecordID = metadata.hierarchicalRootRecordID
      else {
        reportIssue("Attempting to share without root record information.")
        return
      }
      let container = type(of: container).createContainer(identifier: metadata.containerIdentifier)
      _ = try await container.accept(metadata)
      try await syncEngines.shared?.fetchChanges(
        CKSyncEngine.FetchChangesOptions(
          scope: .zoneIDs([rootRecordID.zoneID]),
          operationGroup: nil
        )
      )
    }

    /// Whether or not the ``SyncEngine`` is currently writing changes to the database.
    ///
    /// See <doc:CloudKitSync#Updating-triggers-to-be-compatible-with-synchronization> for more info.
    @DatabaseFunction("sqlitedata_icloud_syncEngineIsSynchronizingChanges")
    public static var isSynchronizing: Bool {
      if _isCreatingTemporaryTrigger {
        reportIssue(
          """
          Invoked 'SyncEngine.isSynchronizing' at trigger creation, which is unexpected. Use \
          'SyncEngine.$isSynchronizing' to invoke at trigger execution, instead.
          """
        )
      }
      return _isSynchronizingChanges
    }

    @available(*, deprecated, message: "Use 'SyncEngine.$isSynchronizing', instead.")
    public static func isSynchronizingChanges() -> some QueryExpression<Bool> {
      $isSynchronizing
    }

    package struct ZoneFetchProgress: Sendable {
      var completed = 0
      var total = 0
    }
    package let zoneFetchProgress = LockIsolated(ZoneFetchProgress())

    /// Derives the current activity and hands it to the delegate.
    ///
    /// Send wins over fetch when both are in flight: it is the phase the user
    /// is actually waiting on, and the one that produces visible results.
    private func reportSyncActivity() async {
      guard let delegate else { return }
      let progress = zoneFetchProgress.value
      let sending = await MainActor.run { sendingChangesCount > 0 }
      let fetching = await MainActor.run { fetchingChangesCount > 0 }

      let activity: SyncActivity =
        if sending {
          .sendingChanges
        } else if fetching {
          progress.total > 0
            ? .fetchingZoneChanges(completed: progress.completed, total: progress.total)
            : .fetchingDatabaseChanges
        } else {
          .idle
        }
      await delegate.syncEngine(self, syncActivityChanged: activity)
    }

    private var sendingChangesCount: Int {
      get {
        observationRegistrar.access(self, keyPath: \.isSendingChanges)
        return activityCounts.withValue(\.sendingChangesCount)
      }
      set {
        observationRegistrar.withMutation(of: self, keyPath: \.isSendingChanges) {
          activityCounts.withValue { $0.sendingChangesCount = newValue }
        }
      }
    }
    private var fetchingChangesCount: Int {
      get {
        observationRegistrar.access(self, keyPath: \.isFetchingChanges)
        return activityCounts.withValue(\.fetchingChangesCount)
      }
      set {
        observationRegistrar.withMutation(of: self, keyPath: \.isFetchingChanges) {
          activityCounts.withValue { $0.fetchingChangesCount = newValue }
        }
      }
    }
  }

  extension PrimaryKeyedTable {
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    fileprivate static func createTriggers(
      foreignKeysByTableName: [String: [ForeignKey]],
      tablesByName: [String: any SynchronizableTable],
      defaultZone: CKRecordZone,
      privateTables: [any SynchronizableTable],
      db: Database
    ) throws {
      let parentForeignKey =
        foreignKeysByTableName[tableName]?.count == 1
        ? foreignKeysByTableName[tableName]?.first
        : nil

      for trigger in metadataTriggers(
        parentForeignKey: parentForeignKey,
        defaultZone: defaultZone,
        privateTables: privateTables
      ) {
        try trigger.execute(db)
      }
    }

    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    fileprivate static func dropTriggers(
      defaultZone: CKRecordZone,
      privateTables: [any SynchronizableTable],
      db: Database
    ) throws {
      for trigger in metadataTriggers(
        parentForeignKey: nil,
        defaultZone: defaultZone,
        privateTables: privateTables
      )
      .reversed() {
        try trigger.drop().execute(db)
      }
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine: CKSyncEngineDelegate {
    /// Forwards to the app's delegate so it can narrow the fetch scope.
    ///
    /// Unimplemented, this returns the context's options and the engine walks
    /// every zone in the database — including zones the app does not own and
    /// whose records it will discard. See `SyncEngineDelegate`.
    ///
    /// **The name has to be exactly this.** `CKSyncEngineDelegate` declares
    /// `nextFetchChangesOptions(_:syncEngine:)` and supplies a default
    /// implementation, so a near-miss spelling — `syncEngine(_:fetchChangesOptions:)`,
    /// say — compiles cleanly, satisfies nothing, and is never called. The
    /// app's scope is then silently ignored and every fetch walks the whole
    /// database. Verified against the SDK: there is no `fetchChangesOptions`
    /// symbol in the protocol.
    public func nextFetchChangesOptions(
      _ context: CKSyncEngine.FetchChangesContext,
      syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
      guard let delegate else { return context.options }
      return await delegate.syncEngine(self, fetchChangesOptions: context)
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
      if let diagnostics = delegate as? any SyncEngineFetchDiagnosticsDelegate,
        let observation = FetchDiagnostic(
          event, scope: syncEngine.database.databaseScope, defaultZone: defaultZone.zoneID
        )
      {
        diagnostics.syncEngine(self, observedFetch: observation)
      }
      guard let event = Event(event)
      else {
        reportIssue("Unrecognized event received: \(event)")
        return
      }
      await handleEvent(event, syncEngine: syncEngine)
    }

    package func handleEvent(_ event: Event, syncEngine: any SyncEngineProtocol) async {
      #if DEBUG
        logger.log(event, syncEngine: syncEngine)
      #endif

      switch event {
      case .accountChange(let changeType):
        await handleAccountChange(changeType: changeType, syncEngine: syncEngine)
      case .stateUpdate(let stateSerialization):
        await handleStateUpdate(stateSerialization: stateSerialization, syncEngine: syncEngine)
      case .fetchedDatabaseChanges(let modifications, let deletions):
        // The zone list that is about to be fetched — the only place a
        // denominator for the fetch phase exists.
        zoneFetchProgress.withValue {
          $0.total = modifications.count
          $0.completed = 0
        }
        await reportSyncActivity()
        await handleFetchedDatabaseChanges(
          modifications: modifications,
          deletions: deletions,
          syncEngine: syncEngine
        )
      case .sentDatabaseChanges:
        break
      case .fetchedRecordZoneChanges(let modifications, let deletions):
        await handleFetchedRecordZoneChanges(
          modifications: modifications,
          deletions: deletions,
          syncEngine: syncEngine
        )
      case .sentRecordZoneChanges(
        let savedRecords,
        let failedRecordSaves,
        let deletedRecordIDs,
        let failedRecordDeletes
      ):
        await handleSentRecordZoneChanges(
          savedRecords: savedRecords,
          failedRecordSaves: failedRecordSaves,
          deletedRecordIDs: deletedRecordIDs,
          failedRecordDeletes: failedRecordDeletes,
          syncEngine: syncEngine
        )

      case .willFetchRecordZoneChanges:
        await MainActor.run {
          fetchingChangesCount += 1
        }
        await reportSyncActivity()
      case .didFetchRecordZoneChanges:
        await MainActor.run {
          fetchingChangesCount -= 1
        }
        zoneFetchProgress.withValue { $0.completed += 1 }
        await reportSyncActivity()

      case .willFetchChanges:
        await MainActor.run {
          fetchingChangesCount += 1
        }
        zoneFetchProgress.setValue(ZoneFetchProgress())
        await reportSyncActivity()
      case .didFetchChanges:
        await MainActor.run {
          fetchingChangesCount -= 1
        }
        zoneFetchProgress.setValue(ZoneFetchProgress())
        await reportSyncActivity()

      case .willSendChanges:
        await MainActor.run {
          sendingChangesCount += 1
        }
        await reportSyncActivity()
      case .didSendChanges:
        await MainActor.run {
          sendingChangesCount -= 1
        }
        await reportSyncActivity()

      @unknown default:
        break
      }
    }

    public func nextRecordZoneChangeBatch(
      _ context: CKSyncEngine.SendChangesContext,
      syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
      await nextRecordZoneChangeBatch(
        reason: context.reason,
        options: context.options,
        syncEngine: syncEngine
      )
    }

    package func nextRecordZoneChangeBatch(
      reason: CKSyncEngine.SyncReason = .scheduled,
      options: CKSyncEngine.SendChangesOptions = CKSyncEngine.SendChangesOptions(scope: .all),
      syncEngine: any SyncEngineProtocol
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
      let stateChangeCount = syncEngine.state.pendingRecordZoneChanges.count
      var changes = await pendingRecordZoneChanges(options: options, syncEngine: syncEngine)
      guard !changes.isEmpty
      else { return nil }

      // What survived the scope filter, and what the sort put at the front.
      //
      // The batch's own table says what the *resolver* did with each change,
      // but says nothing about changes that never reached it. On a stuck
      // migration that was the whole question: 2,331 changes sat in
      // `state.pendingRecordZoneChanges` — 76 areas and 63 projects among
      // them — and every batch came back containing only todos, with no
      // "Missing table"/"Missing record" rows to explain the rest. That
      // leaves exactly two candidates, the scope filter and the sort, and
      // neither was observable.
      //
      // Composition rather than a total: the ordering is the point. Parents
      // must lead, and "1,350 todos" tells you nothing about whether the 76
      // areas are at the front, at the back, or gone.
      func composition(_ list: [CKSyncEngine.PendingRecordZoneChange]) -> String {
        var counts: [String: Int] = [:]
        for change in list {
          let name: String? =
            switch change {
            case .saveRecord(let id): id.tableName
            case .deleteRecord(let id): id.tableName
            @unknown default: nil
            }
          counts[name ?? "<unresolved>", default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }
          .map { "\($0.key)=\($0.value)" }
          .joined(separator: " ")
      }
      let filteredComposition = composition(changes)

      // `sort(by:)` requires a strict weak ordering, and the predicate this
      // replaced was not one: when either table could not be resolved it
      // answered `true`, so for an unresolvable `r` and any `a` both
      // `cmp(r, a)` and `cmp(a, r)` were true. Swift leaves the result of the
      // *entire* sort unspecified in that case, not merely the pairs
      // involved, and a real migration hit exactly that — thirteen records of
      // a table absent from `tablesByOrder` put 1,350 todos ahead of the 76
      // areas they reference, every todo failed `referenceViolation` against
      // a parent that was consequently never sent, and the campaign
      // deadlocked across ten launches.
      //
      // `topologicallyAscending` is total: an unresolved table takes `.max`
      // for saves and `.min` for deletes (unknown last, either way), equal
      // indices tie-break on the table name, and `nil` is handled explicitly
      // rather than by a catch-all. Deferring to it also means one definition
      // of the ordering rather than two that can drift.
      changes.sort(by: pendingChangeIsAscending)

      logger.info(
        """
        nextRecordZoneChangeBatch: state=\(stateChangeCount, privacy: .public) \
        afterScope=\(changes.count, privacy: .public) [\(filteredComposition, privacy: .public)] \
        sortedHead=[\(composition(Array(changes.prefix(20))), privacy: .public)]
        """
      )

      #if DEBUG
        let state = LockIsolated(NextRecordZoneChangeBatchLoggingState())
        defer {
          let state = state.withValue(\.self)
          if let tabularDescription = state.tabularDescription {
            logger.debug(
              """
              SQLiteData (\(syncEngine.database.databaseScope.label).db) \
              nextRecordZoneChangeBatch: \(reason)
                \(tabularDescription)
              """
            )
          }
        }
      #endif

      let batch = await syncEngine.recordZoneChangeBatch(pendingChanges: changes) { recordID in
        // `withErrorReporting` collapses a thrown read and an empty result into
        // the same nil, so this has to be an explicit do/catch: a failure to
        // *ask* is not an answer. Treating it as one dropped the pending change,
        // and that drop is permanent — the pending set is the only thing a later
        // launch replays. That is how a row ends up stamped as queued, absent
        // from the server, and never retried again.
        let found: (SyncMetadata, CKRecord?)?
        do {
          found = try await metadatabase.read { db in
            try SyncMetadata
              .find(recordID)
              .select { ($0, $0._lastKnownServerRecordAllFields) }
              .fetchOne(db)
          }
        } catch {
          logger.error(
            """
            nextRecordZoneChangeBatch(\(recordID.recordName, privacy: .public)): \
            metadata read failed, leaving change pending — \
            \(error.localizedDescription, privacy: .public)
            """
          )
          reportIssue(error, .sqliteDataCloudKitFailure)
          return nil
        }
        guard let (metadata, allFields) = found
        else {
          syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
          return nil
        }

        var missingTable: CKRecord.ID?
        var missingRecord: CKRecord.ID?
        var sentRecord: CKRecord.ID?
        #if DEBUG
          defer {
            state.withValue { [missingTable, missingRecord, sentRecord] in
              if let missingTable {
                $0.events.append("⚠️ Missing table")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(missingTable.recordName)
              }
              if let missingRecord {
                $0.events.append("⚠️ Missing record")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(missingRecord.recordName)
              }
              if let sentRecord {
                $0.events.append("➡️ Sending")
                $0.recordTypes.append(metadata.recordType)
                $0.recordNames.append(sentRecord.recordName)
              }
            }
          }
        #endif

        guard let table = tablesByName[metadata.recordType]
        else {
          // Dropping a pending change means this row will never reach the
          // server, and its children will violate against it for as long as
          // both exist. That was previously a `#if DEBUG` breadcrumb in an
          // in-memory array, so an exported log showed a record type simply
          // never being sent, with nothing to say why. Say it out loud.
          logger.error(
            """
            nextRecordZoneChangeBatch: dropping \
            \(recordID.recordName, privacy: .public) — no table registered for \
            record type '\(metadata.recordType, privacy: .public)'
            """
          )
          syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
          missingTable = recordID
          return nil
        }
        func open<T>(_: some SynchronizableTable<T>) async -> CKRecord? {
          let row =
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              // NB: Fake 'sending' result.
              nonisolated(unsafe) var result: T.QueryOutput?
              try await userDatabase.read { db in
                result =
                  try T
                  .unscoped
                  .where {
                    #sql("\($0.primaryKey) = \(bind: metadata.recordPrimaryKey)")
                  }
                  .fetchOne(db)
              }
              return result
            }
            ?? nil
          guard let row
          else {
            // Same again: metadata says this row should sync and the row is
            // not there. Usually benign — a delete that raced the batch — but
            // indistinguishable in a log from a record the engine simply never
            // offered, which is the shape of a campaign that cannot converge.
            logger.error(
              """
              nextRecordZoneChangeBatch: dropping \
              \(recordID.recordName, privacy: .public) — no row in \
              '\(metadata.recordType, privacy: .public)' for its primary key
              """
            )
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            missingRecord = recordID
            return nil
          }

          let record =
            allFields
            ?? CKRecord(
              recordType: metadata.recordType,
              recordID: recordID
            )
          if let parentRecordName = metadata.parentRecordName,
            !privateTables.contains(where: { $0.base.tableName == metadata.recordType })
          {
            record.parent = CKRecord.Reference(
              recordID: CKRecord.ID(
                recordName: parentRecordName,
                zoneID: recordID.zoneID
              ),
              action: .none
            )
          } else {
            record.parent = nil
          }

          record.update(
            with: T(queryOutput: row),
            userModificationTime: metadata.userModificationTime,
            encryptsScalarFields: encryptsScalarFields
          )
          await refreshLastKnownServerRecord(record)
          sentRecord = recordID
          return record
        }
        return await open(table)
      }
      return batch
    }

    private func pendingRecordZoneChanges(
      options: CKSyncEngine.SendChangesOptions,
      syncEngine: any SyncEngineProtocol
    ) async -> [CKSyncEngine.PendingRecordZoneChange] {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await enqueueLocallyPendingChanges(scope: syncEngine.database.databaseScope)
      }
      var changes = syncEngine.state.pendingRecordZoneChanges.filter(options.scope.contains)
      guard !changes.isEmpty
      else { return [] }

      let deletedRecordIDs: [CKRecord.ID] = changes.compactMap {
        switch $0 {
        case .saveRecord(_):
          return nil
        case .deleteRecord(let recordID):
          return recordID
        @unknown default:
          return nil
        }
      }

      if syncEngine.database.databaseScope == .shared {
        let (sharesToDelete, recordsWithRoot):
          ([CKShare?], [(lastKnownServerRecord: CKRecord?, rootLastKnownServerRecord: CKRecord?)]) =
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              guard !deletedRecordIDs.isEmpty
              else { return ([], []) }

              return try await metadatabase.read { db in
                let sharesToDelete =
                  try SyncMetadata
                  .findAll(deletedRecordIDs)
                  .where(\.isShared)
                  .select(\.share)
                  .fetchAll(db)

                let recordsWithRoot =
                  try With {
                    SyncMetadata
                      .findAll(deletedRecordIDs)
                      .where { $0.parentRecordName.is(nil) }
                      .select {
                        RecordWithRoot.Columns(
                          parentRecordName: $0.parentRecordName,
                          recordName: $0.recordName,
                          lastKnownServerRecord: $0.lastKnownServerRecord,
                          rootRecordName: $0.recordName,
                          rootLastKnownServerRecord: $0.lastKnownServerRecord
                        )
                      }
                      .union(
                        all: true,
                        SyncMetadata
                          .join(RecordWithRoot.all) { $1.recordName.is($0.parentRecordName) }
                          .select { metadata, tree in
                            RecordWithRoot.Columns(
                              parentRecordName: metadata.parentRecordName,
                              recordName: metadata.recordName,
                              lastKnownServerRecord: metadata.lastKnownServerRecord,
                              rootRecordName: tree.rootRecordName,
                              rootLastKnownServerRecord: tree.rootLastKnownServerRecord
                            )
                          }
                      )
                  } query: {
                    RecordWithRoot
                      .select { ($0.lastKnownServerRecord, $0.rootLastKnownServerRecord) }
                  }
                  .fetchAll(db)

                return (sharesToDelete, recordsWithRoot)
              }
            }
            ?? ([], [])

        let shareRecordIDsToDelete = sharesToDelete.compactMap(\.?.recordID)

        for recordWithRoot in recordsWithRoot {
          guard
            let lastKnownServerRecord = recordWithRoot.lastKnownServerRecord,
            let rootLastKnownServerRecord = recordWithRoot.rootLastKnownServerRecord
          else { continue }
          guard let rootShareRecordID = rootLastKnownServerRecord.share?.recordID
          else { continue }
          guard shareRecordIDsToDelete.contains(rootShareRecordID)
          else { continue }
          changes.removeAll(where: { $0 == .deleteRecord(lastKnownServerRecord.recordID) })
          syncEngine.state.remove(
            pendingRecordZoneChanges: [.deleteRecord(lastKnownServerRecord.recordID)]
          )
        }
      }

      await withErrorReporting(.sqliteDataCloudKitFailure) {
        guard !deletedRecordIDs.isEmpty
        else { return }
        try await userDatabase.write { db in
          try SyncMetadata
            .findAll(deletedRecordIDs)
            .delete()
            .execute(db)
        }
      }

      return changes
    }

    package func handleAccountChange(
      changeType: CKSyncEngine.Event.AccountChange.ChangeType,
      syncEngine: any SyncEngineProtocol
    ) async {
      guard syncEngine === syncEngines.private
      else { return }

      switch changeType {
      case .signIn:
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(defaultZone)])
        await withErrorReporting {
          try await enqueueUnknownRecordsForCloudKit()
        }
        await delegate?.syncEngine(self, accountChanged: changeType)
      case .signOut, .switchAccounts:
        guard let delegate
        else {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await deleteLocalData()
          }
          return
        }
        await delegate.syncEngine(self, accountChanged: changeType)

      @unknown default:
        break
      }
    }

    package func handleStateUpdate(
      stateSerialization: CKSyncEngine.State.Serialization,
      syncEngine: any SyncEngineProtocol
    ) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          try StateSerialization.upsert {
            StateSerialization.Draft(
              scope: syncEngine.database.databaseScope,
              data: stateSerialization
            )
          }
          .execute(db)
        }
      }
    }

    package func handleFetchedDatabaseChanges(
      modifications: [CKRecordZone.ID],
      deletions: [(zoneID: CKRecordZone.ID, reason: CKDatabase.DatabaseChange.Deletion.Reason)],
      syncEngine: any SyncEngineProtocol
    ) async {
      let defaultZoneDeleted =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var defaultZoneDeleted = false
            for (zoneID, reason) in deletions {
              switch reason {
              case .deleted, .purged:
                try deleteRecords(in: zoneID, db: db)
                if zoneID == self.defaultZone.zoneID {
                  defaultZoneDeleted = true
                }
              case .encryptedDataReset:
                try uploadRecords(in: zoneID, db: db)
              @unknown default:
                reportIssue("Unknown deletion reason: \(reason)")
              }
            }
            return defaultZoneDeleted
          }
        }
        ?? false
      if defaultZoneDeleted {
        syncEngine.state.add(pendingDatabaseChanges: [.saveZone(self.defaultZone)])
      }
      @Sendable
      func deleteRecords(in zoneID: CKRecordZone.ID, db: Database) throws {
        let recordTypes = Dictionary(
          grouping:
            try SyncMetadata
            .where { $0.zoneName.eq(zoneID.zoneName) && $0.ownerName.eq(zoneID.ownerName) }
            .select { ($0.recordType, $0.recordPrimaryKey) }
            .fetchAll(db),
          by: \.0
        )
        .mapValues {
          $0.map(\.1)
        }
        for (recordType, primaryKeys) in recordTypes {
          guard let table = tablesByName[recordType]
          else { continue }
          func open<T: PrimaryKeyedTable>(_: some SynchronizableTable<T>) {
            withErrorReporting(.sqliteDataCloudKitFailure) {
              try T.unscoped.where { #sql("\($0.primaryKey)").in(primaryKeys) }.delete().execute(db)
            }
          }
          open(table)
        }
      }
      @Sendable
      func uploadRecords(in zoneID: CKRecordZone.ID, db: Database) throws {
        let recordTypes = Set(
          try SyncMetadata
            .where(\.hasLastKnownServerRecord)
            .select(\.lastKnownServerRecord)
            .fetchAll(db)
            .compactMap { $0?.recordID.zoneID == zoneID ? $0?.recordType : nil }
        )
        var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        for recordType in recordTypes {
          guard let table = tablesByName[recordType]
          else { continue }
          func open<T>(_: some SynchronizableTable<T>) {
            withErrorReporting(.sqliteDataCloudKitFailure) {
              pendingRecordZoneChanges.append(
                contentsOf: try T.unscoped.select(\._recordName).fetchAll(db).map {
                  .saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID))
                }
              )
            }
          }
          open(table)
        }
        syncEngine.state.add(pendingRecordZoneChanges: pendingRecordZoneChanges)
      }
    }

    package func handleFetchedRecordZoneChanges(
      modifications: [CKRecord] = [],
      deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)] = [],
      syncEngine: any SyncEngineProtocol
    ) async {
      let deletedRecordIDsByRecordType = OrderedDictionary(
        grouping: deletions.sorted { lhs, rhs in
          topologicallyAscending(
            lhsTableName: lhs.recordType,
            rhsTableName: rhs.recordType,
            rootFirst: false
          )
        },
        by: \.recordType
      )
      .mapValues { OrderedSet($0.map(\.recordID)) }
      for (recordType, recordIDs) in deletedRecordIDsByRecordType {
        if let table = tablesByName[recordType] {
          func open<T>(_: some SynchronizableTable<T>) async {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              try await userDatabase.write { db in
                try T
                  .unscoped
                  .where {
                    #sql("\($0.primaryKey)").in(
                      SyncMetadata.findAll(recordIDs)
                        .select(\.recordPrimaryKey)
                    )
                  }
                  .delete()
                  .execute(db)

                try UnsyncedRecordID
                  .findAll(recordIDs)
                  .delete()
                  .execute(db)
              }
            }
          }
          await open(table)
        } else if recordType == CKRecord.SystemType.share {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await deleteShares(shareRecordIDs: recordIDs)
          }
        } else {
          // NB: Deleting a record from a table we do not currently recognize.
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await userDatabase.write { db in
              try SyncMetadata
                .findAll(recordIDs)
                .delete()
                .execute(db)
            }
          }
        }
      }

      struct RecordAndAssets {
        let record: CKRecord
        let assets: [String: Data]
      }

      let modificationRecordIDs = Set(modifications.map(\.recordID))
      var (cachedUnsyncedRecords, unsyncedRecordIDs): ([RecordAndAssets], Set<CKRecord.ID>) =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var unsyncedRecordIDsToDelete: Set<CKRecord.ID> = []
            var cachedUnsyncedRecords: [RecordAndAssets] = []
            var unsyncedRecordIDs: Set<CKRecord.ID> = []
            for unsyncedRecordID in try UnsyncedRecordID.all.fetchAll(db) {
              let recordID = CKRecord.ID(unsyncedRecordID: unsyncedRecordID)
              if modificationRecordIDs.contains(recordID) {
                unsyncedRecordIDsToDelete.insert(recordID)
              } else if let record = unsyncedRecordID.record?.copy() as? CKRecord {
                cachedUnsyncedRecords
                  .append(
                    RecordAndAssets(
                      record: record,
                      assets: unsyncedRecordID.assets
                    )
                  )
              } else {
                unsyncedRecordIDs.insert(recordID)
              }
            }
            if !unsyncedRecordIDsToDelete.isEmpty {
              try UnsyncedRecordID
                .findAll(unsyncedRecordIDsToDelete)
                .delete()
                .execute(db)
            }
            return (cachedUnsyncedRecords, unsyncedRecordIDs)
          }
        }
        ?? ([], [])

      var unsyncedRecords: [CKRecord] = []
      for recordAndAssets in cachedUnsyncedRecords {
        let (record, assets) = (recordAndAssets.record, recordAndAssets.assets)
        do {
          for (key, data) in assets {
            let url = URL.temporaryDirectory.appendingPathComponent(uuid.wrappedValue().uuidString)
            try dataManager.wrappedValue.save(data, to: url)
            record[key] = CKAsset.init(fileURL: url)
          }
          unsyncedRecords.append(record)
        } catch {
          unsyncedRecordIDs.insert(record.recordID)
        }
      }
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        let orderedUnsyncedRecordIDs = unsyncedRecordIDs.sorted {
          topologicallyAscending(
            lhsTableName: $0.tableName,
            rhsTableName: $1.tableName,
            rootFirst: true
          )
        }
        try await syncEngine.database.records(for: orderedUnsyncedRecordIDs) { results in
          for (recordID, result) in results {
            switch result {
            case .success(let record):
              unsyncedRecords.append(record)
            case .failure(let error as CKError) where error.code == .unknownItem:
              try await userDatabase.write { db in
                try UnsyncedRecordID.find(recordID).delete().execute(db)
              }
            case .failure:
              continue
            }
          }
        }
      }

      let modifications = (modifications + unsyncedRecords).sorted { lhs, rhs in
        topologicallyAscending(
          lhsTableName: lhs.recordType,
          rhsTableName: rhs.recordType,
          rootFirst: true
        )
      }

      let (fetchedShares, shareRecordIDs): ([CKShare], Set<CKRecord.ID>) =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var fetchedShares: [CKShare] = []
            var shareRecordIDs: Set<CKRecord.ID> = []
            for record in modifications {
              if let share = record as? CKShare {
                fetchedShares.append(share)
              } else {
                upsertFromServerRecord(record, db: db)
                if let shareReference = record.share {
                  shareRecordIDs.insert(shareReference.recordID)
                }
              }
            }
            shareRecordIDs.subtract(fetchedShares.map(\.recordID))
            return (fetchedShares, shareRecordIDs)
          }
        }
        ?? ([], [])

      var shares = fetchedShares
      try? await syncEngine.database.records(for: Array(shareRecordIDs)) { results in
        for result in results.values {
          guard let share = try? result.get() as? CKShare
          else { continue }
          shares.append(share)
        }
      }

      await withTaskGroup(of: Void.self) { group in
        for share in shares {
          group.addTask {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              try await self.cacheShare(share)
            }
          }
        }
      }
    }

    /// A total order over table names, so `sort(by:)` has the strict weak
    /// ordering it requires.
    ///
    /// `package` so the ordering itself can be tested. Asserting it through a
    /// sorted batch is indirect and unreliable — an invalid predicate leaves
    /// the result *unspecified*, so a test can pass on luck. The property
    /// worth pinning is asymmetry, and that has to be asked directly.
    /// The order a batch of pending changes is sent in.
    ///
    /// A named function rather than a closure inside
    /// `nextRecordZoneChangeBatch` so it can be tested directly. It has to
    /// be: `sort(by:)` leaves the result *unspecified* when its predicate is
    /// not a strict weak ordering, so asserting on a sorted batch cannot
    /// prove the predicate is sound — at any given size and input
    /// permutation a broken one may produce the right answer by luck, and
    /// the version this replaced did exactly that in tests while
    /// deadlocking a real account.
    package func pendingChangeIsAscending(
      _ lhs: CKSyncEngine.PendingRecordZoneChange,
      _ rhs: CKSyncEngine.PendingRecordZoneChange
    ) -> Bool {
      switch (lhs, rhs) {
      case (.saveRecord(let lhs), .saveRecord(let rhs)):
        // Parents first: a child CloudKit rejects for a missing parent is
        // only recoverable if the parent is already on its way.
        return topologicallyAscending(
          lhsTableName: lhs.tableName, rhsTableName: rhs.tableName, rootFirst: true
        )
      case (.deleteRecord(let lhs), .deleteRecord(let rhs)):
        // Children first, for the mirror-image reason.
        return topologicallyAscending(
          lhsTableName: lhs.tableName, rhsTableName: rhs.tableName, rootFirst: false
        )
      case (.saveRecord, .deleteRecord):
        return false
      case (.deleteRecord, .saveRecord):
        return true
      @unknown default:
        // `false` means "no opinion", which is always a legal answer. The
        // `true` that used to be here was the same asymmetry bug a second
        // time: two values of a future case compared true in both directions.
        return false
      }
    }

    package func topologicallyAscending(
      lhsTableName: String?,
      rhsTableName: String?,
      rootFirst: Bool
    ) -> Bool {
      switch (lhsTableName, rhsTableName) {
      case (nil, nil), (nil, _):
        return false
      case (_, nil):
        return true
      case (.some(let lhs), .some(let rhs)):
        let lhsIndex = tablesByOrder[lhs] ?? (rootFirst ? .max : .min)
        let rhsIndex = tablesByOrder[rhs] ?? (rootFirst ? .max : .min)
        guard lhsIndex != rhsIndex
        else {
          return lhs < rhs
        }
        return rootFirst ? lhsIndex < rhsIndex : lhsIndex > rhsIndex
      }
    }

    package func handleSentRecordZoneChanges(
      savedRecords: [CKRecord] = [],
      failedRecordSaves: [(record: CKRecord, error: CKError)] = [],
      deletedRecordIDs: [CKRecord.ID] = [],
      failedRecordDeletes: [CKRecord.ID: CKError] = [:],
      syncEngine: any SyncEngineProtocol
    ) async {
      // Recorded *before* the loop below writes anything, because the
      // reference-violation guard has to judge failures against the state as
      // it was when the server processed this batch — not against state this
      // function has since produced. See the `.referenceViolation` case.
      //
      // Both halves of the response count. A parent that failed alongside its
      // child is just as "not on the server yet" as one that succeeded
      // alongside it — more so — and CloudKit fails an entire batch together,
      // so a parent cancelled by a sibling's error (`operationCancelled`)
      // lands here rather than in `savedRecords`.
      let sentInThisBatch = Set(savedRecords.map(\.recordID))
        .union(failedRecordSaves.map(\.record.recordID))

      for savedRecord in savedRecords {
        await refreshLastKnownServerRecord(savedRecord)
      }

      var newPendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
      var newPendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] = []
      defer {
        syncEngine.state.add(pendingDatabaseChanges: newPendingDatabaseChanges)
        syncEngine.state.add(pendingRecordZoneChanges: newPendingRecordZoneChanges)
      }
      var permissionFailedRecordTypes: [CKRecord.ID: String] = [:]
      for (failedRecord, error) in failedRecordSaves {
        func clearServerRecord() async {
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await userDatabase.write { db in
              try SyncMetadata
                .find(failedRecord.recordID)
                .update { $0.setLastKnownServerRecord(nil) }
                .execute(db)
            }
          }
        }

        switch error.code {
        case .serverRecordChanged:
          guard let serverRecord = error.serverRecord else { continue }
          await upsertFromServerRecord(serverRecord)
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))

        case .zoneNotFound:
          let zone = CKRecordZone(zoneID: failedRecord.recordID.zoneID)
          newPendingDatabaseChanges.append(.saveZone(zone))
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          await clearServerRecord()

        case .unknownItem:
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          await clearServerRecord()

        case .serverRejectedRequest:
          await clearServerRecord()

        case .referenceViolation:
          guard
            let recordPrimaryKey = failedRecord.recordID.recordPrimaryKey,
            let table = tablesByName[failedRecord.recordType],
            foreignKeysByTableName[table.base.tableName]?.count == 1,
            let foreignKey = foreignKeysByTableName[table.base.tableName]?.first
          else {
            continue
          }

          // A reference violation says only that the server has no parent
          // record. There are two very different reasons for that:
          //
          //   * The parent was on the server and something deleted it.
          //     Converging means applying the foreign key action locally,
          //     which is what the code below does.
          //   * The parent has never been uploaded, because this batch
          //     carried a child ahead of its parent. Nothing is wrong with
          //     the data at all.
          //
          // Only the first warrants touching local rows. Treating the second
          // as a deletion destroys records the user still has, and it is not
          // an edge case: any bulk insert — an import, a restore, a first
          // sync — queues thousands of records at once with no ordering
          // guarantee between parents and children.
          //
          // The discriminator is whether the parent has a last-known server
          // record. Note that "does the parent row still exist locally" will
          // NOT do: when a remote deletion has been sent but not yet fetched,
          // the parent is still present locally, and re-queueing it there
          // would resurrect a record the remote deliberately deleted.
          // A parent that appears anywhere in *this* batch does not count as
          // "was ever uploaded" for a child that failed in the same response.
          //
          // CloudKit does not order a batch internally, so it can process the
          // child before the parent and return both together. Two shapes of
          // that have been observed on real migrations:
          //
          //   * The parent succeeded. The loop above has already written its
          //     last-known server record by the time this runs, so asking the
          //     metadatabase reports `true` and the child is read as "parent
          //     deleted remotely" — the destructive branch — when the parent
          //     had simply not landed yet. (158 sub-todo violations, 79 rows
          //     deleted, every parent present on the server moments later.)
          //   * The parent failed too, with `operationCancelled`, because a
          //     sibling in the batch errored and CloudKit abandoned the rest.
          //     It is emphatically not on the server, yet the destructive
          //     branch still ran for all 86 of its children — which is why
          //     `sentInThisBatch` covers failures as well as saves.
          //
          // That is precisely the bulk-insert case this guard exists for, and
          // it was the one case it got backwards.
          let parentRecordID = failedRecord.parent?.recordID
          // Split rather than `||`ed: `await` may not appear to the right of a
          // non-assignment operator, and short-circuiting matters — the
          // same-batch check is free, the metadatabase read is not.
          var parentIsPending = false
          var parentSentInThisBatch = false
          if let parentRecordID {
            parentSentInThisBatch = sentInThisBatch.contains(parentRecordID)
            if parentSentInThisBatch {
              parentIsPending = true
            } else {
              parentIsPending = await !parentWasEverUploaded(parentRecordID)
            }
          }
          if let parentRecordID, parentIsPending {
            logger.debug(
              """
              referenceViolation: re-queueing parent then child rather than \
              applying the foreign key locally \
              (child: \(failedRecord.recordID.recordName, privacy: .public), \
              parent: \(parentRecordID.recordName, privacy: .public), \
              parentSentInThisBatch: \(parentSentInThisBatch, privacy: .public))
              """
            )
            newPendingRecordZoneChanges.append(.saveRecord(parentRecordID))
            newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
            continue
          }

          // Falling through here deletes local rows. It should only ever
          // happen for a parent that genuinely existed on the server and was
          // deleted there; say so out loud, because the last time this was
          // wrong it cost 79 rows and was invisible.
          logger.error(
            """
            referenceViolation: applying the foreign key action LOCALLY for \
            \(failedRecord.recordID.recordName, privacy: .public) — parent \
            \(failedRecord.parent?.recordID.recordName ?? "<none>", privacy: .public) \
            was uploaded previously and is now absent from the server
            """
          )

          func open<T>(_: some SynchronizableTable<T>) async throws {
            try await userDatabase.write { db in
              try $_isSynchronizingChanges.withValue(false) {
                switch foreignKey.onDelete {
                case .cascade:
                  try T
                    .unscoped
                    .where { #sql("\($0.primaryKey) = \(bind: recordPrimaryKey)") }
                    .delete()
                    .execute(db)
                case .restrict:
                  preconditionFailure(
                    "'RESTRICT' foreign key actions not supported for parent relationships."
                  )
                case .setDefault:
                  guard
                    let recordType = try RecordType.find(T.tableName).fetchOne(db),
                    let columnInfo = recordType.tableInfo.first(where: {
                      $0.name == foreignKey.from
                    })
                  else { return }
                  let defaultValue = columnInfo.defaultValue ?? "NULL"
                  try #sql(
                    """
                    UPDATE \(T.self)
                    SET \(quote: foreignKey.from, delimiter: .identifier) = (\(raw: defaultValue))
                    WHERE (\(T.primaryKey)) = (\(bind: recordPrimaryKey))
                    """
                  )
                  .execute(db)
                  break
                case .setNull:
                  try #sql(
                    """
                    UPDATE \(T.self)
                    SET \(quote: foreignKey.from, delimiter: .identifier) = NULL
                    WHERE (\(T.primaryKey)) = (\(bind: recordPrimaryKey))
                    """
                  )
                  .execute(db)
                case .noAction:
                  preconditionFailure(
                    "'NO ACTION' foreign key actions not supported for parent relationships."
                  )
                }
              }
            }
          }
          await withErrorReporting(.sqliteDataCloudKitFailure) {
            try await open(table)
          }

        case .permissionFailure:
          guard
            failedRecord.recordID.recordPrimaryKey != nil,
            tablesByName[failedRecord.recordType] != nil
          else { continue }
          permissionFailedRecordTypes[failedRecord.recordID] = failedRecord.recordType

        case .batchRequestFailed:
          newPendingRecordZoneChanges.append(.saveRecord(failedRecord.recordID))
          break

        case .quotaExceeded:
          await withErrorReporting {
            try await userDatabase.write { db in
              try PendingRecordZoneChange.insert {
                PendingRecordZoneChange(
                  .saveRecord(failedRecord.recordID),
                  databaseScope: failedRecord.recordID.zoneID.databaseScope
                )
              }
              .execute(db)
            }
          }

        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
          .notAuthenticated, .operationCancelled,
          .internalError, .partialFailure, .badContainer, .requestRateLimited, .missingEntitlement,
          .invalidArguments, .resultsTruncated, .assetFileNotFound,
          .assetFileModified, .incompatibleVersion, .constraintViolation, .changeTokenExpired,
          .badDatabase, .limitExceeded, .userDeletedZone, .tooManyParticipants,
          .alreadyShared, .managedAccountRestricted, .participantMayNeedVerification,
          .serverResponseLost, .assetNotAvailable, .accountTemporarilyUnavailable:
          continue
        #if canImport(FoundationModels)
          case .participantAlreadyInvited:
            continue
        #endif
        @unknown default:
          continue
        }
      }

      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await container.sharedCloudDatabase.records(
          for: Array(permissionFailedRecordTypes.keys)
        ) { results in
          for (recordID, result) in results {
            await withErrorReporting(.sqliteDataCloudKitFailure) {
              do {
                await upsertFromServerRecord(try result.get(), force: true)
              } catch let error as CKError where error.code == .unknownItem {
                guard
                  let recordPrimaryKey = recordID.recordPrimaryKey,
                  let recordType = permissionFailedRecordTypes[recordID],
                  let table = tablesByName[recordType]
                else { return }
                func open<T>(_: some SynchronizableTable<T>) async throws {
                  try await userDatabase.write { db in
                    try T
                      .unscoped
                      .where { #sql("\($0.primaryKey) = \(bind: recordPrimaryKey)") }
                      .delete()
                      .execute(db)
                  }
                }
                try await open(table)
              }
            }
          }
        }
      }

      let enqueuedUnsyncedRecordID =
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await userDatabase.write { db in
            var enqueuedUnsyncedRecordID = false
            for (failedRecordID, error) in failedRecordDeletes {
              switch error.code {
              case .referenceViolation:
                enqueuedUnsyncedRecordID = true
                try UnsyncedRecordID.insert {
                  UnsyncedRecordID(recordID: failedRecordID)
                } onConflictDoUpdate: { _ in
                }
                .execute(db)
                syncEngine.state.remove(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                break
              case .batchRequestFailed:
                syncEngine.state.add(pendingRecordZoneChanges: [.deleteRecord(failedRecordID)])
                break
              case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                .notAuthenticated, .operationCancelled, .internalError, .partialFailure,
                .badContainer, .requestRateLimited, .missingEntitlement, .invalidArguments,
                .resultsTruncated, .assetFileNotFound, .assetFileModified, .incompatibleVersion,
                .constraintViolation, .changeTokenExpired, .badDatabase, .quotaExceeded,
                .limitExceeded, .userDeletedZone, .tooManyParticipants, .alreadyShared,
                .managedAccountRestricted, .participantMayNeedVerification, .serverResponseLost,
                .assetNotAvailable, .accountTemporarilyUnavailable, .permissionFailure,
                .unknownItem, .serverRecordChanged, .serverRejectedRequest, .zoneNotFound:
                break
              #if canImport(FoundationModels)
                case .participantAlreadyInvited:
                  break
              #endif
              @unknown default:
                break
              }
            }
            return enqueuedUnsyncedRecordID
          }
        }
        ?? false
      if enqueuedUnsyncedRecordID {
        await handleFetchedRecordZoneChanges(syncEngine: syncEngine)
      }

      await updateQuotaExceeded(
        syncEngine: syncEngine,
        savedRecords: savedRecords,
        failedRecordSaves: failedRecordSaves
      )

      // Reported last, once this batch's re-queueing is scheduled, so a
      // delegate that reacts by rate limiting its own CloudKit work is not
      // racing the engine's recovery. The engine needs no help retrying;
      // the app does need to know the account's limiter is closed, because
      // it shares one with every other path it writes through.
      if !failedRecordSaves.isEmpty, let delegate {
        await delegate.syncEngine(self, didFailToSendRecords: failedRecordSaves)
      }
    }

    private func updateQuotaExceeded(
      syncEngine: any SyncEngineProtocol,
      savedRecords: [CKRecord],
      failedRecordSaves: [(record: CKRecord, error: CKError)]
    ) async {
      let hasQuotaExceededFailure =
        failedRecordSaves
        .contains(where: { $0.error.code == .quotaExceeded })
      if hasQuotaExceededFailure {
        updateQuotaExceeded(
          isExceeded: true,
          scope: syncEngine.database.databaseScope
        )
      } else if !savedRecords.isEmpty {
        updateQuotaExceeded(
          isExceeded: false,
          scope: syncEngine.database.databaseScope
        )
        await withErrorReporting(.sqliteDataCloudKitFailure) {
          try await enqueueLocallyPendingChanges(scope: syncEngine.database.databaseScope)
        }
      }
      func updateQuotaExceeded(isExceeded: Bool, scope: CKDatabase.Scope) {
        let isExceeded = self.quotaExceeded.withValue { quotaExceeded -> Bool? in
          guard isExceeded != quotaExceeded[scope] else { return nil }
          defer { quotaExceeded[scope] = isExceeded }
          return isExceeded
        }
        guard let isExceeded
        else { return }
        delegate?.syncEngine(self, quotaExceeded: isExceeded, scope: scope)
      }
    }

    private func cacheShare(_ share: CKShare) async throws {
      let metadata = try await withRateLimiting {
        try await container.shareMetadata(for: share, shouldFetchRootRecord: false)
      }
      guard let rootRecordID = metadata.hierarchicalRootRecordID
      else { return }
      try await userDatabase.write { db in
        try SyncMetadata
          .find(rootRecordID)
          .update { $0.share = #bind(share) }
          .execute(db)
      }
    }

    func deleteShares(shareRecordIDs: OrderedSet<CKRecord.ID>) async throws {
      let rootRecordIDs = try await metadatabase.read { db in
        try SyncMetadata
          .where(\.isShared)
          .select { ($0.share, $0.recordName, $0.zoneName, $0.ownerName) }
          .fetchAll(db)
          .compactMap { share, recordName, zoneName, ownerName -> CKRecord.ID? in
            guard let share, shareRecordIDs.contains(share.recordID)
            else { return nil }
            return CKRecord.ID(
              recordName: recordName,
              zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
            )
          }
      }
      try await container.privateCloudDatabase.records(for: rootRecordIDs) { results in
        try await userDatabase.write { db in
          for (rootRecordID, result) in results {
            withErrorReporting(.sqliteDataCloudKitFailure) {
              let rootRecord = try result.get()
              try SyncMetadata
                .find(rootRecordID)
                .update {
                  $0.setLastKnownServerRecord(rootRecord)
                  $0.share = #bind(nil)
                }
                .execute(db)
            }
          }
        }
      }
    }

    /// Whether a record has ever been accepted by the server, per its
    /// last-known server record.
    ///
    /// Distinguishes a parent that was deleted remotely (uploaded once, so
    /// this is `true`) from one that has simply not been sent yet (`false`).
    ///
    /// Note what this does *not* ask. `hasLastKnownServerRecord` is the
    /// obvious-looking discriminator and it is the wrong one:
    /// `refreshLastKnownServerRecord` is called from
    /// `nextRecordZoneChangeBatch` on the record it has just built, so the
    /// column is populated when a row is *queued*, long before the server has
    /// seen it. It means "we have a record for this row", not "the server took
    /// it". Asking it cost 22 sub-todos on a real migration — every parent
    /// merely queued, cancelled, and still waiting to upload.
    ///
    /// A change tag does mean that. CloudKit assigns it, so it is `nil` on a
    /// locally-built `CKRecord` and non-`nil` on anything the server handed
    /// back — from a save or a fetch alike — and `encodeSystemFields` carries
    /// it through the metadata blob.
    ///
    /// Answers `false` when the answer cannot be determined. The caller's
    /// `true` branch deletes local rows, so an undeterminable answer must not
    /// select it: re-queueing a parent that was in fact deleted remotely costs
    /// one redundant upload, which the next fetch corrects, while deleting on a
    /// failed read costs the user their data.
    ///
    /// Each outcome is logged distinctly. The branch taken here decides whether
    /// rows get deleted, and it has been guessed at from the outside twice; the
    /// log should say which one ran.
    private func parentWasEverUploaded(_ recordID: CKRecord.ID) async -> Bool {
      do {
        let lastKnownServerRecord: CKRecord? = try await metadatabase.read { db in
          try SyncMetadata
            .find(recordID)
            .select(\.lastKnownServerRecord)
            .fetchOne(db)
            ?? nil
        }
        let wasAccepted = lastKnownServerRecord?.wasAcceptedByServer ?? false
        // "no server record" covers two very different states — no metadata
        // row at all, and a metadata row for something never uploaded — and
        // the earlier wording ("no record in metadata") read as the first
        // while usually meaning the second. Distinguish them: one is a
        // bookkeeping fault, the other is an ordinary not-yet-sent parent.
        let detail: String
        if lastKnownServerRecord != nil {
          detail = wasAccepted ? "server record, change tag set" : "server record, no change tag"
        } else {
          detail = "no server record — never uploaded, or no metadata row"
        }
        logger.debug(
          """
          parentWasEverUploaded(\(recordID.recordName, privacy: .public)): \
          \(wasAccepted, privacy: .public) (\(detail, privacy: .public))
          """
        )
        return wasAccepted
      } catch {
        logger.error(
          """
          parentWasEverUploaded(\(recordID.recordName, privacy: .public)): \
          read failed, treating as never uploaded — \
          \(error.localizedDescription, privacy: .public)
          """
        )
        return false
      }
    }

    private func upsertFromServerRecord(
      _ serverRecord: CKRecord,
      force: Bool = false
    ) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          upsertFromServerRecord(serverRecord, force: force, db: db)
        }
      }
    }

    private func upsertFromServerRecord(
      _ serverRecord: CKRecord,
      force: Bool = false,
      db: Database
    ) {
      withErrorReporting(.sqliteDataCloudKitFailure) {
        guard
          let recordPrimaryKey = serverRecord.recordID.recordPrimaryKey,
          serverRecord.encryptedValues[CKRecord.userModificationTimeKey] != nil
        else {
          return
        }

        try SyncMetadata.insert {
          SyncMetadata(
            recordPrimaryKey: recordPrimaryKey,
            recordType: serverRecord.recordType,
            zoneName: serverRecord.recordID.zoneID.zoneName,
            ownerName: serverRecord.recordID.zoneID.ownerName,
            parentRecordPrimaryKey: serverRecord.parent?.recordID.recordPrimaryKey,
            parentRecordType: serverRecord.parent?.recordID.tableName,
            lastKnownServerRecord: serverRecord,
            _lastKnownServerRecordAllFields: serverRecord,
            share: nil,
            userModificationTime: serverRecord.userModificationTime
          )
        } onConflict: {
          ($0.recordPrimaryKey, $0.recordType)
        } doUpdate: {
          if tablesByName[serverRecord.recordType] == nil {
            $0.setLastKnownServerRecord(serverRecord)
          } else {
            $0.zoneName = serverRecord.recordID.zoneID.zoneName
            $0.ownerName = serverRecord.recordID.zoneID.ownerName
          }
        }
        .execute(db)

        guard
          let metadata = try SyncMetadata.find(serverRecord.recordID).fetchOne(db),
          let table = tablesByName[serverRecord.recordType]
        else {
          return
        }

        serverRecord.userModificationTime = metadata.userModificationTime

        func open<T>(_ table: some SynchronizableTable<T>) throws {
          var columnNames: [String] = T.TableColumns.writableColumns.map(\.name)
          if !force,
            let allFields = metadata._lastKnownServerRecordAllFields,
            let row = try T.unscoped.find(#sql("\(bind: metadata.recordPrimaryKey)")).fetchOne(db)
          {
            serverRecord.update(
              with: allFields,
              row: T(queryOutput: row),
              columnNames: &columnNames,
              parentForeignKey: foreignKeysByTableName[T.tableName]?.count == 1
                ? foreignKeysByTableName[T.tableName]?.first
                : nil,
              encryptsScalarFields: encryptsScalarFields
            )
          }

          do {
            try $_currentZoneID.withValue(serverRecord.recordID.zoneID) {
              let query = upsert(
                table, record: serverRecord, columnNames: columnNames,
                encryptsScalarFields: encryptsScalarFields
              )
              try #sql(query).execute(db)
            }
            try UnsyncedRecordID.find(serverRecord.recordID).delete().execute(db)
            try SyncMetadata
              .find(serverRecord.recordID)
              .update { $0.setLastKnownServerRecord(serverRecord) }
              .execute(db)
          } catch {
            guard
              let error = error as? DatabaseError,
              error.resultCode == .SQLITE_CONSTRAINT,
              error.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY
            else {
              throw error
            }
            try UnsyncedRecordID.insert {
              UnsyncedRecordID(record: serverRecord)
            } onConflict: {
              ($0.recordName, $0.zoneName, $0.ownerName)
            } doUpdate: {
              $0.assets = $1.assets
              $0.record = $1.record
            }
            .execute(db)
          }
        }
        try open(table)
      }
    }

    private func refreshLastKnownServerRecord(_ record: CKRecord) async {
      await withErrorReporting(.sqliteDataCloudKitFailure) {
        try await userDatabase.write { db in
          let metadata = try SyncMetadata.find(record.recordID).fetchOne(db)
          func updateLastKnownServerRecord() throws {
            try SyncMetadata
              .find(record.recordID)
              .update { $0.setLastKnownServerRecord(record) }
              .execute(db)
          }

          if let lastKnownDate = metadata?.lastKnownServerRecord?._modificationDate {
            if let recordDate = record._modificationDate, lastKnownDate <= recordDate {
              try updateLastKnownServerRecord()
            }
          } else {
            try updateLastKnownServerRecord()
          }
        }
      }
    }

    private func updateQuery<T>(
      for _: some SynchronizableTable<T>,
      record: CKRecord,
      columnNames: some Collection<String>,
      changedColumnNames: some Collection<String>
    ) -> QueryFragment {
      let nonPrimaryKeyChangedColumns =
        changedColumnNames
        .filter {
          $0 != T.primaryKey.name && record.hasSet(key: $0)
        }
      guard
        !nonPrimaryKeyChangedColumns.isEmpty
      else {
        return ""
      }
      var query: QueryFragment = "INSERT INTO \(T.self) ("
      query.append(columnNames.map { "\(quote: $0)" }.joined(separator: ", "))
      query.append(") VALUES (")
      query.append(
        columnNames
          .map { columnName in
            if let asset = record[columnName] as? CKAsset {
              let data = try? asset.fileURL.map { try dataManager.wrappedValue.load($0) }
              if data == nil {
                reportIssue("Asset data not found on disk")
              }
              return data?.queryFragment ?? "NULL"
            } else {
              return record.scalarFields(encrypted: encryptsScalarFields)[columnName]?
                .queryFragment ?? "NULL"
            }
          }
          .joined(separator: ", ")
      )
      query.append(") ON CONFLICT(\(quote: T.primaryKey.name)) DO UPDATE SET ")
      query.append(" ")
      query.append(
        nonPrimaryKeyChangedColumns
          .map { columnName in
            if let asset = record[columnName] as? CKAsset {
              let data = try? asset.fileURL.map { try dataManager.wrappedValue.load($0) }
              if data == nil {
                reportIssue("Asset data not found on disk")
              }
              return
                "\(quote: columnName) = \(data?.queryFragment ?? #""excluded".\#(quote: columnName)"#)"
            } else {
              let value = record.scalarFields(encrypted: encryptsScalarFields)[columnName]?
                .queryFragment ?? #""excluded".\#(quote: columnName)"#
              return "\(quote: columnName) = \(value)"
            }
          }
          .joined(separator: ",")
      )
      return query
    }
  }

  @available(macOS 14, iOS 17, tvOS 17, watchOS 10, *)
  extension CKSyncEngine.PendingRecordZoneChange {
    var id: CKRecord.ID? {
      switch self {
      case .saveRecord(let id):
        return id
      case .deleteRecord(let id):
        return id
      @unknown default:
        reportIssue(
          """
          Unrecognized 'PendingRecordZoneChange'. Open an issue at \
          https://github.com/pointfreeco/sqlite-data if you run into this.
          """
        )
        return nil
      }
    }
  }

  @available(macOS 14, iOS 17, tvOS 17, watchOS 10, *)
  extension CKSyncEngine.PendingDatabaseChange {
    var zoneID: CKRecordZone.ID? {
      switch self {
      case .saveZone(let zone):
        return zone.zoneID
      case .deleteZone(let id):
        return id
      @unknown default:
        return nil
      }
    }
  }

  extension CKRecord.ID {
    package var tableName: String? {
      guard
        let i = recordName.utf8.lastIndex(of: UTF8.CodeUnit(ascii: ":")),
        let j = recordName.utf8.index(i, offsetBy: 1, limitedBy: recordName.utf8.endIndex)
      else { return nil }
      let recordTypeBytes = recordName.utf8[j...]
      guard !recordTypeBytes.isEmpty else { return nil }
      return String(Substring(recordTypeBytes))
    }

    var recordPrimaryKey: String? {
      guard
        let i = recordName.utf8.lastIndex(of: UTF8.CodeUnit(ascii: ":"))
      else { return nil }
      let recordPrimaryKeyBytes = recordName.utf8[..<i]
      guard
        !recordPrimaryKeyBytes.isEmpty
      else { return nil }
      return String(Substring(recordPrimaryKeyBytes))
    }
  }

  extension CKRecordZone.ID {
    fileprivate var databaseScope: CKDatabase.Scope {
      ownerName == CKCurrentUserDefaultName ? .private : .shared
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    /// What ``SyncEngine/retryRecordsNeverAcceptedByCloudKit()`` re-queued.
    ///
    /// Records are grouped by type rather than reduced to a count, because a
    /// stall that is one record type is a different fault from a stall spread
    /// evenly across the store — the first points at that type's schema or its
    /// parent, the second at the campaign. A bare number cannot tell them
    /// apart, and by the time the retry succeeds the evidence is gone.
    public struct UnacceptedRecordsReport: Sendable, Equatable {
      /// The record names re-queued, keyed by record type.
      public let recordNamesByRecordType: [String: [String]]

      /// How many rows were skipped because they are soft-deleted and awaiting
      /// a delete of their own. Reported rather than hidden: a large number
      /// here means deletes are backing up, which looks identical to a stalled
      /// upload from the outside.
      public let skippedSoftDeletedCount: Int

      /// The number of records re-queued.
      public var count: Int {
        recordNamesByRecordType.values.reduce(0) { $0 + $1.count }
      }

      public var isEmpty: Bool { count == 0 }

      /// The record types re-queued, most records first.
      public var recordTypesByFrequency: [(recordType: String, count: Int)] {
        recordNamesByRecordType
          .map { (recordType: $0.key, count: $0.value.count) }
          .sorted { ($0.count, $1.recordType) > ($1.count, $0.recordType) }
      }

      /// A one-line summary for a log: per-type counts, then a sample of names.
      ///
      /// The sample is capped. Naming a few records is what makes a report
      /// checkable against the server afterwards; naming four thousand only
      /// makes the log unreadable.
      public func logDescription(sampleLimit: Int = 10) -> String {
        guard !isEmpty
        else {
          return skippedSoftDeletedCount > 0
            ? "nothing to retry (\(skippedSoftDeletedCount) soft-deleted row(s) skipped)"
            : "nothing to retry"
        }
        let byType =
          recordTypesByFrequency
          .map { "\($0.recordType): \($0.count)" }
          .joined(separator: ", ")
        let sample =
          recordNamesByRecordType
          .values
          .flatMap { $0 }
          .sorted()
          .prefix(sampleLimit)
          .joined(separator: ", ")
        let elided = count > sampleLimit ? ", …+\(count - sampleLimit) more" : ""
        let skipped =
          skippedSoftDeletedCount > 0
          ? " (skipped \(skippedSoftDeletedCount) soft-deleted)"
          : ""
        return "re-queued \(count) record(s) never accepted by CloudKit\(skipped) — "
          + "\(byType) — \(sample)\(elided)"
      }

      /// The default log summary.
      public var logDescription: String { logDescription() }
    }
  }

  extension String {
    package static let sqliteDataCloudKitSchemaName = "sqlitedata_icloud"
    package static let sqliteDataCloudKitFailure = "SQLiteData CloudKit Failure"
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension URL {
    package static func metadatabase(
      databasePath: String,
      containerIdentifier: String?
    ) throws -> URL {
      let databasePath = databasePath.isEmpty ? ":memory:" : databasePath
      guard let databaseURL = URL(string: databasePath)
      else {
        struct InvalidDatabasePath: Error {}
        throw InvalidDatabasePath()
      }
      guard !databaseURL.isInMemory
      else {
        return URL(string: "file:\(String.sqliteDataCloudKitSchemaName)?mode=memory&cache=shared")!
      }
      return
        databaseURL.deletingLastPathComponent().appending(
          component: ".\(databaseURL.deletingPathExtension().lastPathComponent)"
        )
        .appendingPathExtension("metadata\(containerIdentifier.map { "-\($0)" } ?? "").sqlite")
    }

    package var isInMemory: Bool {
      path.isEmpty
        || path.hasPrefix(":memory:")
        || absoluteString.hasPrefix(":memory:")
        || URLComponents(url: self, resolvingAgainstBaseURL: false)?
          .queryItems?
          .contains(where: { $0.name == "mode" && $0.value == "memory" })
          == true
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  package struct SyncEngines {
    private let rawValue: (private: any SyncEngineProtocol, shared: any SyncEngineProtocol)?
    init() {
      rawValue = nil
    }
    init(private: any SyncEngineProtocol, shared: any SyncEngineProtocol) {
      rawValue = (`private`, shared)
    }
    var isRunning: Bool {
      rawValue != nil
    }
    package var `private`: (any SyncEngineProtocol)? {
      guard let `private` = rawValue?.private
      else {
        if isRunning {
          reportIssue("Private sync engine has not been set.")
        }
        return nil
      }
      return `private`
    }
    package var `shared`: (any SyncEngineProtocol)? {
      guard let `shared` = rawValue?.shared
      else {
        if isRunning {
          reportIssue("Shared sync engine has not been set.")
        }
        return nil
      }
      return `shared`
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension Database {
    /// Attaches the metadatabase to an existing database connection.
    ///
    /// Invoke this method when preparing your database connection in order to allow querying the
    /// ``SyncMetadata`` table (see <doc:CloudKitSync#Accessing-CloudKit-metadata> for more info):
    ///
    /// ```swift
    /// func appDatabase() -> any DatabaseWriter {
    ///   var configuration = Configuration()
    ///   configuration.prepareDatabase = { db in
    ///     db.attachMetadatabase()
    ///     …
    ///   }
    /// }
    /// ```
    ///
    /// By default this method will use the container identifier assigned in your app's
    /// entitlements. If you wish to use a different container identifier then you can provide
    /// the `containerIdentifier` argument.
    ///
    /// See <doc:PreparingDatabase> for more information on preparing your database.
    ///
    /// - Parameter containerIdentifier: The identifier of the CloudKit container used to
    /// synchronize data. Defaults to the value set in the app's entitlements.
    public func attachMetadatabase(containerIdentifier: String? = nil) throws {
      @Dependency(\.context) var context
      let containerIdentifier =
        containerIdentifier
        ?? ModelConfiguration(groupContainer: .automatic).cloudKitContainerIdentifier
        ?? (context != .live ? "container" : nil)

      guard let containerIdentifier else {
        throw SyncEngine.SchemaError.noCloudKitContainer
      }

      let databasePath = try PragmaDatabaseList.select(\.file).fetchOne(self)
      guard let databasePath else {
        struct PathError: Error {}
        throw SyncEngine.SchemaError(
          reason: .unknown,
          debugDescription: """
            Expected to load a database path from the connection, but failed to do so.
            """
        )
      }
      let url = try URL.metadatabase(
        databasePath: databasePath,
        containerIdentifier: containerIdentifier
      )
      let path = url.isInMemory ? url.absoluteString : url.path(percentEncoded: false)
      let database: any DatabaseWriter =
        url.isInMemory
        ? try DatabaseQueue(path: path)
        : try DatabasePool(path: path)
      _ = try database.read { db in
        try #sql("SELECT 1").execute(db)
      }
      try #sql(
        """
        ATTACH DATABASE \(bind: path) AS \(quote: .sqliteDataCloudKitSchemaName)
        """
      )
      .execute(self)
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    package struct SchemaError: LocalizedError {
      package enum Reason {
        case cycleDetected
        case invalidForeignKey(ForeignKey)
        case invalidForeignKeyAction(ForeignKey)
        case invalidTableName(String)
        case metadatabaseMismatch(attachedPath: String, syncEngineConfiguredPath: String)
        case noCloudKitContainer
        case nonNullColumnsWithoutDefault(tableName: String, columnNames: [String])
        case unknown
        case uniquenessConstraint
      }
      package let reason: Reason
      package let debugDescription: String

      package var errorDescription: String? {
        "Could not synchronize data with iCloud."
      }

      static let noCloudKitContainer = Self(
        reason: .noCloudKitContainer,
        debugDescription: """
          No default CloudKit container found. Make sure to enable iCloud entitlements in your \
          app's "Signing & Capabilities" and add a container identifier.
          """
      )
    }

    fileprivate func validateSchema() throws {
      let tableNames = Set(tables.map { $0.base.tableName })
      for tableName in tableNames {
        if tableName.contains(":") {
          throw SyncEngine.SchemaError(
            reason: .invalidTableName(tableName),
            debugDescription: "Table name contains invalid character ':'"
          )
        }
      }
      try userDatabase.read { db in
        for (tableName, foreignKeys) in foreignKeysByTableName {
          let invalidForeignKey = foreignKeys.first(where: { tablesByName[$0.table] == nil })
          if let invalidForeignKey {
            throw SyncEngine.SchemaError(
              reason: .invalidForeignKey(invalidForeignKey),
              debugDescription: """
                Foreign key \
                \(tableName.debugDescription).\(invalidForeignKey.from.debugDescription) \
                references table \(invalidForeignKey.table.debugDescription) that is not \
                synchronized. Update 'SyncEngine.init' to synchronize \
                \(invalidForeignKey.table.debugDescription). 
                """
            )
          }

          if foreignKeys.count == 1,
            let foreignKey = foreignKeys.first,
            [.restrict, .noAction].contains(foreignKey.onDelete)
          {
            throw SyncEngine.SchemaError(
              reason: .invalidForeignKeyAction(foreignKey),
              debugDescription: """
                Foreign key \(tableName.debugDescription).\(foreignKey.from.debugDescription) \
                action not supported. Must be 'CASCADE', 'SET DEFAULT' or 'SET NULL'.
                """
            )
          }
        }

        for table in tables {
          func open<T>(_: some SynchronizableTable<T>) throws {
            let columnsWithUniqueConstraints = try PragmaIndexList<T>
              .where { $0.isUnique && $0.origin.neq("pk") }
              .select(\.name)
              .fetchAll(db)
            if !columnsWithUniqueConstraints.isEmpty {
              throw SyncEngine.SchemaError(
                reason: .uniquenessConstraint,
                debugDescription: """
                  Uniqueness constraints are not supported for synchronized tables.
                  """
              )
            }
          }
          try open(table)
        }
      }
    }
  }

  package protocol SynchronizableTable<Base>: Hashable, Sendable {
    associatedtype Base: PrimaryKeyedTable & _SendableMetatype
    where
      Base.PrimaryKey.QueryOutput: IdentifierStringConvertible,
      Base.TableColumns.PrimaryColumn: WritableTableColumnExpression
    var base: Base.Type { get }
  }

  package struct SynchronizedTable<
    Base: PrimaryKeyedTable & _SendableMetatype
  >: SynchronizableTable
  where
    Base.PrimaryKey.QueryOutput: IdentifierStringConvertible,
    Base.TableColumns.PrimaryColumn: WritableTableColumnExpression
  {
    package init(for table: Base.Type = Base.self) {}
    package var base: Base.Type { Base.self }
  }

  private struct HashableSynchronizedTable: Hashable {
    let type: any SynchronizableTable
    init(_ type: any SynchronizableTable) {
      self.type = type
    }
    func hash(into hasher: inout Hasher) {
      hasher.combine(ObjectIdentifier(type.base))
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.type.base == rhs.type.base
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func tablesByOrder(
    userDatabase: UserDatabase,
    tables: [any SynchronizableTable],
    tablesByName: [String: any SynchronizableTable]
  ) throws -> [String: Int] {
    let tableDependencies = try userDatabase.read { db in
      var dependencies: OrderedDictionary<HashableSynchronizedTable, [any SynchronizableTable]> =
        [:]
      for table in tables {
        func open<T>(_: some SynchronizableTable<T>) throws -> [String] {
          try PragmaForeignKeyList<T>
            .order(by: \.table)
            .select(\.table)
            .fetchAll(db)
        }
        let toTables = try open(table)
        for toTable in toTables {
          guard let toTableType = tablesByName[toTable]
          else { continue }
          dependencies[HashableSynchronizedTable(table), default: []].append(toTableType)
        }
      }
      return dependencies
    }

    var visited = Set<HashableSynchronizedTable>()
    var marked = Set<HashableSynchronizedTable>()
    var result: [String: Int] = [:]
    // Every table, not just those that turned up as a dependency key.
    //
    // `tableDependencies` only gains a key for a table with an *outgoing*
    // foreign key, and a table is otherwise reached only by recursing into
    // someone else's dependencies. So a table with no foreign keys in either
    // direction — legitimate for anything referenced only by soft, unenforced
    // columns — was silently absent from the result.
    //
    // That is not a cosmetic gap. Callers look their table up here and have
    // to decide what a `nil` means, and the sort in
    // `nextRecordZoneChangeBatch` decided it meant "order these arbitrarily",
    // which is not a strict weak ordering and made `sort` undefined for the
    // *whole* batch. On a real migration thirteen such records were enough to
    // put 1,350 todos ahead of the 76 areas they depend on, and every todo
    // then failed with `referenceViolation` against a parent that was never
    // sent. Giving every table an index removes the question.
    //
    // Ordering is unchanged for tables that were already present: `visit` is
    // idempotent through `visited`, and dependencies are still numbered
    // before their dependents.
    for table in tables.map(HashableSynchronizedTable.init) {
      try visit(table: table)
    }
    return result

    func visit(table: HashableSynchronizedTable) throws {
      guard !visited.contains(table)
      else { return }
      guard !marked.contains(table)
      else {
        throw SyncEngine.SchemaError(
          reason: .cycleDetected,
          debugDescription: """
            Cycles are not currently permitted in schemas, e.g. a table that references itself.
            """
        )
      }

      marked.insert(table)
      for dependency in tableDependencies[table] ?? [] {
        try visit(table: HashableSynchronizedTable(dependency))
      }
      marked.remove(table)
      visited.insert(table)
      result[table.type.base.tableName] = result.count
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension Updates<SyncMetadata> {
    mutating func setLastKnownServerRecord(_ lastKnownServerRecord: CKRecord?) {
      self.zoneName = lastKnownServerRecord?.recordID.zoneID.zoneName ?? self.zoneName
      self.ownerName = lastKnownServerRecord?.recordID.zoneID.ownerName ?? self.ownerName
      self.lastKnownServerRecord = #bind(lastKnownServerRecord)
      self._lastKnownServerRecordAllFields = #bind(lastKnownServerRecord)
      if let lastKnownServerRecord {
        self.userModificationTime = #sql(
          """
          max(\(self.userModificationTime), \(lastKnownServerRecord.userModificationTime))
          """
        )
      }
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private func upsert<T>(
    _: some SynchronizableTable<T>,
    record: CKRecord,
    columnNames: some Collection<String>,
    encryptsScalarFields: Bool
  ) -> QueryFragment {
    let setColumnNames = T.TableColumns.writableColumns.map(\.name)
      .filter { record.hasSet(key: $0) }
    guard !setColumnNames.isEmpty
    else {
      return ""
    }
    let columnNames = columnNames.filter { setColumnNames.contains($0) }
    let hasNonPrimaryKeyColumns = columnNames.contains { $0 != T.primaryKey.name }
    var query: QueryFragment = "INSERT INTO \(T.self) ("
    query.append(setColumnNames.map { "\(quote: $0)" }.joined(separator: ", "))
    query.append(") VALUES (")
    query.append(
      setColumnNames
        .map { columnName in
          if let asset = record[columnName] as? CKAsset {
            @Dependency(\.dataManager) var dataManager
            return (try? asset.fileURL.map { try dataManager.load($0) })?
              .queryFragment ?? "NULL"
          } else {
            return record.scalarFields(encrypted: encryptsScalarFields)[columnName]?
              .queryFragment ?? "NULL"
          }
        }
        .joined(separator: ", ")
    )
    query.append(") ON CONFLICT(\(quote: T.primaryKey.name)) DO")
    if hasNonPrimaryKeyColumns {
      query.append(" UPDATE SET ")
      query.append(
        columnNames
          .filter { $0 != T.primaryKey.name }
          .map {
            """
            \(quote: $0) = "excluded".\(quote: $0)
            """
          }
          .joined(separator: ", ")
      )
    } else {
      query.append(" NOTHING")
    }
    return query
  }

  @TaskLocal package var _isSynchronizingChanges = false
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @TaskLocal package var _currentZoneID: CKRecordZone.ID?
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @DatabaseFunction("sqlitedata_icloud_currentZoneName")
  func currentZoneName() -> String? {
    _currentZoneID?.zoneName
  }
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  @DatabaseFunction("sqlitedata_icloud_currentOwnerName")
  func currentOwnerName() -> String? {
    _currentZoneID?.ownerName
  }

  private struct ActivityCounts {
    var sendingChangesCount = 0
    var fetchingChangesCount = 0
  }

  #if DEBUG
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    private struct NextRecordZoneChangeBatchLoggingState {
      var events: [String] = []
      var recordTypes: [String] = []
      var recordNames: [String] = []
      var tabularDescription: String? {
        guard !events.isEmpty
        else { return nil }
        var dataFrame: DataFrame = [
          "event": events,
          "recordType": recordTypes,
          "recordName": recordNames,
        ]
        dataFrame.sort(
          on: ColumnID("event", String.self),
          ColumnID("recordType", String.self),
          ColumnID("recordName", String.self)
        )
        var formattingOptions = FormattingOptions(
          maximumLineWidth: 120,
          maximumCellWidth: 80,
          maximumRowCount: 50,
          includesColumnTypes: false
        )
        formattingOptions.includesRowAndColumnCounts = false
        formattingOptions.includesRowIndices = false
        return
          dataFrame
          .description(options: formattingOptions)
          .replacing("\n", with: "\n  ")
      }
    }
  #endif

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  private final class PendingRecordZoneChangesObserver: TransactionObserver, @unchecked Sendable {
    weak var syncEngine: SyncEngine?

    init(syncEngine: SyncEngine) {
      self.syncEngine = syncEngine
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
    func databaseDidChange(with event: DatabaseEvent) {}

    func databaseDidCommit(_ db: Database) {
      syncEngine?.databaseDidCommit(db: db)
    }

    func databaseDidRollback(_ db: Database) {
      syncEngine?.databaseDidRollback()
    }
  }
#endif
