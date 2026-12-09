#if canImport(CloudKit)
  public import CloudKit
  import CustomDump
  import IssueReporting

  /// An interface for observing ``SyncEngine`` events and customizing ``SyncEngine`` behavior.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  public protocol SyncEngineDelegate: AnyObject, Sendable {
    /// An event indicating a change to the device's iCloud account.
    ///
    /// By default, a sync engine will clear out local data when detecting a logout or account
    /// change. To override this behavior, _e.g._ if you want to prompt the user and let them decide
    /// if they want to clear their local data or not, implement this method, and explicitly call
    /// ``SyncEngine/deleteLocalData()`` if/when the data should be cleared.
    ///
    /// For example, an observable model could override this method to set up some alert state:
    ///
    /// ```swift
    /// @MainActor
    /// @Observable
    /// class MySyncEngineDelegate: SyncEngineDelegate {
    ///   var isResetDataAlertPresented = false
    ///
    ///   func syncEngine(
    ///     _ syncEngine: SyncEngine,
    ///     accountChanged changeType: CKSyncEngine.Event.AccountChange.ChangeType
    ///   ) {
    ///     switch changeType {
    ///     case .signOut, .switchAccounts:
    ///       isResetDataAlertPresented = true
    ///     case .signIn:
    ///       break
    ///     }
    ///   }
    /// }
    /// ```
    ///
    /// And then SwiftUI could drive an alert with this state:
    ///
    /// ```swift
    /// struct MyApp: App {
    ///   @State var syncEngineDelegate = MySyncEngineDelegate()
    ///
    ///   init() {
    ///     prepareDependencies {
    ///       try! $0.bootstrapDatabase(syncEngineDelegate: syncEngineDelegate)
    ///     }
    ///   }
    ///
    ///   var body: some Scene {
    ///     WindowGroup {
    ///       MyRootView()
    ///         .alert(
    ///           "Reset local data?",
    ///           isPresented: $syncEngineDelegate.isDeleteLocalDataAlertPresented
    ///         ) {
    ///           Button("Reset", role: .destructive) {
    ///             Task {
    ///               try await syncEngine.deleteLocalData()
    ///             }
    ///           }
    ///         } message: {
    ///           Text(
    ///             """
    ///             You are no longer logged into iCloud. Would you like to reset your local data \
    ///             to the defaults? This will not affect your data in iCloud.
    ///             """
    ///           )
    ///         }
    ///     }
    ///   }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - syncEngine: The sync engine that generates the event.
    ///   - changeType: The iCloud account's change type.
    func syncEngine(
      _ syncEngine: SyncEngine,
      accountChanged changeType: CKSyncEngine.Event.AccountChange.ChangeType
    ) async

    /// An event indicating that the iCloud database associated with `scope` is full and cannot
    /// store any more records.
    ///
    /// You can use this method to be notified when records can no longer be stored in the user's
    /// iCloud database. The `scope` argument determines which database is full:
    ///
    /// * If `scope` is `.private`, then the currently logged in user's database is full, and you
    /// can let the user know they need to clear up space on their iCloud account or upgrade for
    /// more storage.
    /// * If the `scope` is `.shared`, then an external user has shared a record with the logged
    /// in user, and _their_ iCloud storage is full. You can let the user know that they may want
    /// to contact the owner about upgrading their storage or cleaning up their iCloud account.
    ///
    /// - Parameters:
    ///   - syncEngine: The sync engine that generates the event.
    ///   - quotaExceeded: Determines if records failed to save due to a 'quotaExceeded` error.
    ///   - scope: The database that the event occured on.
    func syncEngine(
      _ syncEngine: SyncEngine,
      quotaExceeded: Bool,
      scope: CKDatabase.Scope
    )

    /// The engine's current sync activity, reported as it changes.
    ///
    /// `CKSyncEngine` completes a full fetch pass across every zone in the
    /// database before it sends anything. On an account carrying many zones
    /// that pass can run for minutes, during which nothing observable moves:
    /// `isSynchronizing` is merely `true`, and no record has been accepted by
    /// the server yet, so an app showing upload progress is pinned at zero
    /// with nothing to say about why.
    ///
    /// This reports the phase, and during the fetch a zone count — the
    /// denominator arrives with `fetchedDatabaseChanges`, which enumerates
    /// the zones about to be fetched — so an app can distinguish "preparing"
    /// from "stuck" and show real movement.
    ///
    /// Records the server refused, with the error it refused them for.
    ///
    /// `CKSyncEngine` handles its own retries, so the engine does not need
    /// the app's help here — but the *app* frequently needs to know. An app
    /// that also writes to CloudKit outside the engine (its own metadata
    /// records, a `NSPersistentCloudKitContainer` mirror it is migrating
    /// away from, telemetry) shares one account-scoped rate limiter with it,
    /// and those paths have no other way to learn that the limiter is
    /// already closed.
    ///
    /// Without this the asymmetry is stark: the engine sends thousands of
    /// records and absorbs every `requestRateLimited` privately, while a
    /// caller writing three records sees the one refusal it earns itself. An
    /// app throttling itself on that evidence is calibrating against the
    /// smallest signal available and piling on with the largest.
    ///
    /// Failures arrive per batch, so a single throttled send reports every
    /// record in it — 250 at a time is typical. Callers that only want to
    /// know *whether* they were throttled should look at the first error
    /// rather than iterate.
    ///
    /// Called after the engine has finished reacting to the batch, so the
    /// re-queueing it does is already scheduled. The default implementation
    /// does nothing.
    func syncEngine(
      _ syncEngine: SyncEngine,
      didFailToSendRecords failures: [(record: CKRecord, error: CKError)]
    ) async

    /// Called on every transition. The default implementation does nothing.
    func syncEngine(
      _ syncEngine: SyncEngine,
      syncActivityChanged activity: SyncEngine.SyncActivity
    ) async

    /// The options to use for the next fetch, so an app can narrow what the
    /// engine walks.
    ///
    /// `CKSyncEngine` is scoped to a *database*, not a zone, and by default
    /// fetches every zone in it. That is the right default, but it is wrong
    /// for an app whose database also contains zones written by something
    /// else — most commonly an `NSPersistentCloudKitContainer` mirroring the
    /// same app's previous storage, whose `com.apple.coredata.cloudkit.*`
    /// zones can outnumber the app's own by an order of magnitude. Those
    /// zones are fetched in full on every pass, and their records are then
    /// discarded here because no table claims their record types.
    ///
    /// Returning `context.options` unchanged preserves the default
    /// behaviour, which is what the default implementation does.
    ///
    /// Called between server requests while fetching, so it can react to
    /// state that changes mid-pass.
    func syncEngine(
      _ syncEngine: SyncEngine,
      fetchChangesOptions context: CKSyncEngine.FetchChangesContext
    ) async -> CKSyncEngine.FetchChangesOptions
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    /// What the engine is doing right now, for progress reporting.
    public enum SyncActivity: Equatable, Sendable {
      case idle
      /// Enumerating which zones have changes; no denominator yet.
      case fetchingDatabaseChanges
      /// Fetching per-zone changes. `total` is the zone count reported by
      /// `fetchedDatabaseChanges`; `completed` counts those finished.
      case fetchingZoneChanges(completed: Int, total: Int)
      case sendingChanges

      /// 0...1 where a denominator exists, else nil.
      public var fractionCompleted: Double? {
        guard case .fetchingZoneChanges(let completed, let total) = self, total > 0
        else { return nil }
        return min(1, Double(completed) / Double(total))
      }
    }
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngineDelegate {
    public func syncEngine(
      _ syncEngine: SyncEngine,
      didFailToSendRecords failures: [(record: CKRecord, error: CKError)]
    ) async {}

    public func syncEngine(
      _ syncEngine: SyncEngine,
      syncActivityChanged activity: SyncEngine.SyncActivity
    ) async {}

    public func syncEngine(
      _ syncEngine: SyncEngine,
      fetchChangesOptions context: CKSyncEngine.FetchChangesContext
    ) async -> CKSyncEngine.FetchChangesOptions {
      context.options
    }

    public func syncEngine(
      _ syncEngine: SyncEngine,
      accountChanged changeType: CKSyncEngine.Event.AccountChange.ChangeType
    ) async {
      switch changeType {
      case .signOut, .switchAccounts:
        await withErrorReporting {
          try await syncEngine.deleteLocalData()
        }
      case .signIn:
        break
      @unknown default:
        break
      }
    }

    public func syncEngine(
      _ syncEngine: SyncEngine,
      quotaExceeded: Bool,
      scope: CKDatabase.Scope
    ) {
    }
  }

  /// Opts into summaries of fetch events delivered by the native CloudKit sync engine.
  /// This does not change fetch options, scheduling, or storage behavior.
  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  public protocol SyncEngineFetchDiagnosticsDelegate: SyncEngineDelegate {
    /// Called before the library handles the native event. Keep this observer lightweight.
    func syncEngine(_ engine: SyncEngine, observedFetch event: SyncEngine.FetchDiagnostic)
  }

  @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
  extension SyncEngine {
    /// A native fetch callback summary, without account, record, or zone identifiers.
    /// A missing event is not evidence that CloudKit did not make a request.
    public struct FetchDiagnostic: Equatable, Sendable {
      public let scope: CKDatabase.Scope
      public let stage: Stage

      public enum Stage: Equatable, Sendable {
        case willFetch(reason: CKSyncEngine.SyncReason?)
        case databaseChanges(
          modifiedZones: Int, deletedZones: Int, defaultZoneModified: Bool, defaultZoneDeleted: Bool
        )
        case willFetchZone(isDefaultZone: Bool)
        /// A delivered batch, not an importer acknowledgement. Zone match is nil for an empty batch.
        case recordBatch(
          modificationsByType: [String: Int], deletionsByType: [String: Int],
          containsDefaultZone: Bool?
        )
        case didFetchZone(isDefaultZone: Bool, errorCode: CKError.Code?)
        case didFetch(reason: CKSyncEngine.SyncReason?)

        package static func summarizeBatch(
          modifications: [(type: String, zone: CKRecordZone.ID)],
          deletions: [(type: String, zone: CKRecordZone.ID)],
          defaultZone: CKRecordZone.ID
        ) -> Self {
          func counts(_ records: [(type: String, zone: CKRecordZone.ID)]) -> [String: Int] {
            records.reduce(into: [:]) { $0[$1.type, default: 0] += 1 }
          }
          return .recordBatch(
            modificationsByType: counts(modifications), deletionsByType: counts(deletions),
            containsDefaultZone: modifications.isEmpty && deletions.isEmpty
              ? nil
              : modifications.contains { $0.zone == defaultZone }
                || deletions.contains { $0.zone == defaultZone }
          )
        }
      }

      init?(_ event: CKSyncEngine.Event, scope: CKDatabase.Scope, defaultZone: CKRecordZone.ID) {
        self.scope = scope
        switch event {
        case .willFetchChanges(let event):
          if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, *) {
            stage = .willFetch(reason: event.context.reason)
          } else {
            stage = .willFetch(reason: nil)
          }
        case .fetchedDatabaseChanges(let event):
          stage = .databaseChanges(
            modifiedZones: event.modifications.count, deletedZones: event.deletions.count,
            defaultZoneModified: event.modifications.contains { $0.zoneID == defaultZone },
            defaultZoneDeleted: event.deletions.contains { $0.zoneID == defaultZone }
          )
        case .willFetchRecordZoneChanges(let event):
          stage = .willFetchZone(isDefaultZone: event.zoneID == defaultZone)
        case .fetchedRecordZoneChanges(let event):
          stage = .summarizeBatch(
            modifications: event.modifications.map { ($0.record.recordType, $0.record.recordID.zoneID) },
            deletions: event.deletions.map { ($0.recordType, $0.recordID.zoneID) },
            defaultZone: defaultZone
          )
        case .didFetchRecordZoneChanges(let event):
          stage = .didFetchZone(isDefaultZone: event.zoneID == defaultZone, errorCode: event.error?.code)
        case .didFetchChanges(let event):
          if #available(iOS 17.2, macOS 14.2, tvOS 17.2, watchOS 10.2, *) {
            stage = .didFetch(reason: event.context.reason)
          } else {
            stage = .didFetch(reason: nil)
          }
        default:
          return nil
        }
      }
    }
  }
#endif
