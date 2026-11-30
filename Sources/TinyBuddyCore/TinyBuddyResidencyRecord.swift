import Foundation

/// What `SMAppService` reports for the embedded resident agent.
///
/// `.unavailable` is not an `SMAppService.Status` case: it is what the app
/// records when ServiceManagement cannot even build the agent service (for
/// example an unbundled test process), so the persisted record can explain a
/// degraded residency instead of silently claiming "not registered".
public enum TinyBuddyResidentAgentStatus: String, Equatable, Sendable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound
    case error
    case unavailable
}

/// Versioned, path-free health record for the resident data source.
///
/// This is a *separate* app-group key (`tinybuddy.residency.v1`) from the
/// combined snapshot. It never carries the snapshot schema, never carries a
/// repository path or name, and is written only by the primary app instance.
/// Readers (Widget, diagnostics, scripts) stay read-only.
public struct TinyBuddyResidencyRecord: Equatable, Sendable {
    public static let currentSchemaVersion = 1
    /// The app-group preferences key. The version is part of the key so a
    /// future schema can start a new lane instead of mutating `v1` in place.
    public static let key = "tinybuddy.residency.v1"

    public enum InstanceRole: String, Equatable, Sendable {
        case primary
        case secondary
    }

    public enum LaunchSource: String, Equatable, Sendable {
        /// Started by the resident LaunchAgent job (login `RunAtLoad` or a
        /// launchd restart). This is the only launchd-supervised case.
        case agent
        /// Started by LaunchServices (Finder, `open`, an installer).
        case user
        case unknown
    }

    public enum AgentRegistration: String, Equatable, Sendable {
        case enabled
        case notRegistered
        case requiresApproval
        case notFound
        case error
        case unavailable

        public init(status: TinyBuddyResidentAgentStatus) {
            switch status {
            case .enabled: self = .enabled
            case .notRegistered: self = .notRegistered
            case .requiresApproval: self = .requiresApproval
            case .notFound: self = .notFound
            case .error: self = .error
            case .unavailable: self = .unavailable
            }
        }
    }

    public enum DataSourceState: String, Equatable, Sendable {
        case healthy
        case degraded
        case blocked
        /// The resident agent is still registered; the user quit the app
        /// deliberately and it will come back at the next login.
        case stoppedByUser
        case unknown
    }

    public var schemaVersion: Int
    public var instanceRole: InstanceRole
    public var launchedAt: Date
    public var launchSource: LaunchSource
    public var lastHeartbeatAt: Date?
    public var lastBoundaryCheckAt: Date?
    public var lastCommittedDayIdentifier: String?
    public var lastCommittedRevision: Int?
    public var agentRegistration: AgentRegistration
    /// The bundle path launchd's job currently points at. A bundle path is
    /// never user data; repository locations are intentionally not modelled.
    public var registeredBundlePath: String?
    public var launchCountInWindow: Int
    /// Launch timestamps that the restart guard still needs. Bounded to the
    /// guard window on every write, and cleared by an intentional exit so only
    /// an unbroken run of unexpected restarts can trip the guard.
    public var recentLaunchTimestamps: [Date]
    /// When this app last asked launchd to take over supervision by exiting
    /// non-zero on purpose. Bounds a handover retry loop.
    public var lastHandoverAt: Date?
    public var dataSourceState: DataSourceState

    public init(
        schemaVersion: Int = TinyBuddyResidencyRecord.currentSchemaVersion,
        instanceRole: InstanceRole = .primary,
        launchedAt: Date,
        launchSource: LaunchSource = .unknown,
        lastHeartbeatAt: Date? = nil,
        lastBoundaryCheckAt: Date? = nil,
        lastCommittedDayIdentifier: String? = nil,
        lastCommittedRevision: Int? = nil,
        agentRegistration: AgentRegistration = .notRegistered,
        registeredBundlePath: String? = nil,
        launchCountInWindow: Int = 1,
        recentLaunchTimestamps: [Date] = [],
        lastHandoverAt: Date? = nil,
        dataSourceState: DataSourceState = .unknown
    ) {
        self.schemaVersion = schemaVersion
        self.instanceRole = instanceRole
        self.launchedAt = launchedAt
        self.launchSource = launchSource
        self.lastHeartbeatAt = lastHeartbeatAt
        self.lastBoundaryCheckAt = lastBoundaryCheckAt
        self.lastCommittedDayIdentifier = lastCommittedDayIdentifier
        self.lastCommittedRevision = lastCommittedRevision
        self.agentRegistration = agentRegistration
        self.registeredBundlePath = registeredBundlePath
        self.launchCountInWindow = launchCountInWindow
        self.recentLaunchTimestamps = recentLaunchTimestamps
        self.lastHandoverAt = lastHandoverAt
        self.dataSourceState = dataSourceState
    }

    /// Field names of the persisted payload. Every key is on this allowlist, so
    /// a new field can only be written by extending the schema deliberately.
    public enum Key {
        public static let schemaVersion = "schemaVersion"
        public static let instanceRole = "instanceRole"
        public static let launchedAt = "launchedAt"
        public static let launchSource = "launchSource"
        public static let lastHeartbeatAt = "lastHeartbeatAt"
        public static let lastBoundaryCheckAt = "lastBoundaryCheckAt"
        public static let lastCommittedDayIdentifier = "lastCommittedDayIdentifier"
        public static let lastCommittedRevision = "lastCommittedRevision"
        public static let agentRegistration = "agentRegistration"
        public static let registeredBundlePath = "registeredBundlePath"
        public static let launchCountInWindow = "launchCountInWindow"
        public static let recentLaunchTimestamps = "recentLaunchTimestamps"
        public static let lastHandoverAt = "lastHandoverAt"
        public static let dataSourceState = "dataSourceState"

        public static let all: [String] = [
            schemaVersion,
            instanceRole,
            launchedAt,
            launchSource,
            lastHeartbeatAt,
            lastBoundaryCheckAt,
            lastCommittedDayIdentifier,
            lastCommittedRevision,
            agentRegistration,
            registeredBundlePath,
            launchCountInWindow,
            recentLaunchTimestamps,
            lastHandoverAt,
            dataSourceState,
        ]
    }
}

/// Reads and writes `TinyBuddyResidencyRecord` in the app-group domain.
public final class TinyBuddyResidencyRecordStore {
    public enum LoadOutcome: Equatable {
        case record(TinyBuddyResidencyRecord)
        /// No record has ever been written.
        case empty
        /// A record exists but was written by a schema this build does not
        /// understand. It is never interpreted and the next write replaces it
        /// with the current schema instead of trying to migrate blind.
        case unsupportedSchemaVersion(Int)
        /// A record exists but does not decode.
        case malformed
    }

    private let defaults: UserDefaults

    public init(userDefaults: UserDefaults = TinyBuddySharedData.makeUserDefaults()) {
        defaults = userDefaults
    }

    public func load() -> LoadOutcome {
        guard let rawValue = defaults.object(forKey: TinyBuddyResidencyRecord.key) else {
            return .empty
        }
        guard let dictionary = rawValue as? [String: Any],
              let schemaVersion = dictionary[TinyBuddyResidencyRecord.Key.schemaVersion] as? Int else {
            return .malformed
        }
        guard schemaVersion == TinyBuddyResidencyRecord.currentSchemaVersion else {
            return .unsupportedSchemaVersion(schemaVersion)
        }
        guard let record = Self.decode(dictionary) else {
            return .malformed
        }
        return .record(record)
    }

    /// Convenience accessor: only a current-schema record is returned.
    public func loadRecord() -> TinyBuddyResidencyRecord? {
        guard case .record(let record) = load() else { return nil }
        return record
    }

    /// Writes the record and returns whether the app-group domain accepted the
    /// write. `CFPreferences` flushes asynchronously, so the caller that needs
    /// the value to survive immediate termination must also call `flush()`.
    @discardableResult
    public func save(_ record: TinyBuddyResidencyRecord) -> Bool {
        let encoded = Self.encode(record)
        guard PropertyListSerialization.propertyList(encoded, isValidFor: .binary) else {
            return false
        }
        defaults.set(encoded, forKey: TinyBuddyResidencyRecord.key)
        return true
    }

    /// Pushes the pending preference write to disk. Used on the termination
    /// path, where the process may exit before the asynchronous flush lands.
    @discardableResult
    public func flush() -> Bool {
        defaults.synchronize()
    }

    @discardableResult
    public func removeRecord() -> Bool {
        defaults.removeObject(forKey: TinyBuddyResidencyRecord.key)
        return defaults.synchronize()
    }

    // MARK: - Coding

    public static func encode(_ record: TinyBuddyResidencyRecord) -> [String: Any] {
        let record = record.normalized()
        var payload: [String: Any] = [
            TinyBuddyResidencyRecord.Key.schemaVersion: record.schemaVersion,
            TinyBuddyResidencyRecord.Key.instanceRole: record.instanceRole.rawValue,
            TinyBuddyResidencyRecord.Key.launchedAt: record.launchedAt,
            TinyBuddyResidencyRecord.Key.launchSource: record.launchSource.rawValue,
            TinyBuddyResidencyRecord.Key.agentRegistration: record.agentRegistration.rawValue,
            TinyBuddyResidencyRecord.Key.launchCountInWindow: max(0, record.launchCountInWindow),
            TinyBuddyResidencyRecord.Key.dataSourceState: record.dataSourceState.rawValue,
        ]
        if let value = record.lastHeartbeatAt {
            payload[TinyBuddyResidencyRecord.Key.lastHeartbeatAt] = value
        }
        if let value = record.lastBoundaryCheckAt {
            payload[TinyBuddyResidencyRecord.Key.lastBoundaryCheckAt] = value
        }
        if let value = record.lastCommittedDayIdentifier {
            payload[TinyBuddyResidencyRecord.Key.lastCommittedDayIdentifier] = value
        }
        if let value = record.lastCommittedRevision {
            payload[TinyBuddyResidencyRecord.Key.lastCommittedRevision] = value
        }
        if let value = record.registeredBundlePath {
            payload[TinyBuddyResidencyRecord.Key.registeredBundlePath] = value
        }
        if !record.recentLaunchTimestamps.isEmpty {
            payload[TinyBuddyResidencyRecord.Key.recentLaunchTimestamps] =
                record.recentLaunchTimestamps
        }
        if let value = record.lastHandoverAt {
            payload[TinyBuddyResidencyRecord.Key.lastHandoverAt] = value
        }
        return payload
    }

    public static func decode(_ payload: [String: Any]) -> TinyBuddyResidencyRecord? {
        guard let schemaVersion = payload[TinyBuddyResidencyRecord.Key.schemaVersion] as? Int,
              schemaVersion == TinyBuddyResidencyRecord.currentSchemaVersion,
              let roleRaw = payload[TinyBuddyResidencyRecord.Key.instanceRole] as? String,
              let role = TinyBuddyResidencyRecord.InstanceRole(rawValue: roleRaw),
              let launchedAt = validDate(payload[TinyBuddyResidencyRecord.Key.launchedAt]),
              let sourceRaw = payload[TinyBuddyResidencyRecord.Key.launchSource] as? String,
              let launchSource = TinyBuddyResidencyRecord.LaunchSource(rawValue: sourceRaw),
              let registrationRaw = payload[TinyBuddyResidencyRecord.Key.agentRegistration] as? String,
              let registration = TinyBuddyResidencyRecord.AgentRegistration(rawValue: registrationRaw),
              let stateRaw = payload[TinyBuddyResidencyRecord.Key.dataSourceState] as? String,
              let dataSourceState = TinyBuddyResidencyRecord.DataSourceState(rawValue: stateRaw),
              let launchCount = payload[TinyBuddyResidencyRecord.Key.launchCountInWindow] as? Int,
              launchCount >= 0 else {
            return nil
        }

        // Optional fields degrade to nil rather than failing the whole record:
        // a heartbeat that could not be written must not hide a valid launch.
        var lastHeartbeatAt: Date?
        if let raw = payload[TinyBuddyResidencyRecord.Key.lastHeartbeatAt] {
            guard let date = validDate(raw) else { return nil }
            lastHeartbeatAt = date
        }
        var lastBoundaryCheckAt: Date?
        if let raw = payload[TinyBuddyResidencyRecord.Key.lastBoundaryCheckAt] {
            guard let date = validDate(raw) else { return nil }
            lastBoundaryCheckAt = date
        }

        var lastCommittedDayIdentifier: String?
        if let raw = payload[TinyBuddyResidencyRecord.Key.lastCommittedDayIdentifier] {
            guard let day = raw as? String, TinyBuddyTimeContext.isValidDayIdentifier(day) else {
                return nil
            }
            lastCommittedDayIdentifier = day
        }

        var lastCommittedRevision: Int?
        if let raw = payload[TinyBuddyResidencyRecord.Key.lastCommittedRevision] {
            guard let revision = raw as? Int, revision >= 0 else { return nil }
            lastCommittedRevision = revision
        }

        var registeredBundlePath: String?
        if let raw = payload[TinyBuddyResidencyRecord.Key.registeredBundlePath] {
            guard let path = raw as? String, isValidBundlePath(path) else { return nil }
            registeredBundlePath = path
        }

        var lastHandoverAt: Date?
        if let raw = payload[TinyBuddyResidencyRecord.Key.lastHandoverAt] {
            guard let date = validDate(raw) else { return nil }
            lastHandoverAt = date
        }

        var recentLaunchTimestamps: [Date] = []
        if let raw = payload[TinyBuddyResidencyRecord.Key.recentLaunchTimestamps] {
            guard let values = raw as? [Any] else { return nil }
            let decoded = values.compactMap(validDate)
            guard decoded.count == values.count else { return nil }
            recentLaunchTimestamps = decoded
        }

        return TinyBuddyResidencyRecord(
            schemaVersion: schemaVersion,
            instanceRole: role,
            launchedAt: launchedAt,
            launchSource: launchSource,
            lastHeartbeatAt: lastHeartbeatAt,
            lastBoundaryCheckAt: lastBoundaryCheckAt,
            lastCommittedDayIdentifier: lastCommittedDayIdentifier,
            lastCommittedRevision: lastCommittedRevision,
            agentRegistration: registration,
            registeredBundlePath: registeredBundlePath,
            launchCountInWindow: launchCount,
            recentLaunchTimestamps: recentLaunchTimestamps,
            lastHandoverAt: lastHandoverAt,
            dataSourceState: dataSourceState
        )
    }

    /// A bundle path is the only path this record may carry. Anything that is
    /// not an absolute `.app` bundle path is rejected, which also keeps a
    /// repository location from ever being persisted through this channel.
    public static func isValidBundlePath(_ value: String) -> Bool {
        guard value.hasPrefix("/"), value.hasSuffix(".app") else { return false }
        guard !value.contains(".git") else { return false }
        let components = value.split(separator: "/")
        // At minimum "<dir>/<name>.app".
        return components.count >= 2
    }

    private static func validDate(_ value: Any?) -> Date? {
        guard let date = value as? Date else { return nil }
        let interval = date.timeIntervalSince1970
        guard interval.isFinite, interval > 0 else { return nil }
        return date
    }
}

extension TinyBuddyResidencyRecord {
    /// Clamps values that could otherwise grow without bound before they are
    /// persisted and drops fields that no longer validate. Timestamp pruning is
    /// deliberately *not* done here: it depends on the writer's clock, and the
    /// controller prunes against its own clock when it appends a launch.
    func normalized() -> TinyBuddyResidencyRecord {
        var copy = self
        copy.launchCountInWindow = max(0, launchCountInWindow)
        copy.recentLaunchTimestamps = recentLaunchTimestamps.sorted()
        if let day = copy.lastCommittedDayIdentifier,
           !TinyBuddyTimeContext.isValidDayIdentifier(day) {
            copy.lastCommittedDayIdentifier = nil
        }
        if let path = copy.registeredBundlePath,
           !TinyBuddyResidencyRecordStore.isValidBundlePath(path) {
            copy.registeredBundlePath = nil
        }
        return copy
    }
}
