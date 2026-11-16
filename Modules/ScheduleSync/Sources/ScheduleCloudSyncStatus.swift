import Foundation
import ScheduleDomain

public nonisolated enum ScheduleCloudSyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case pending
    case synchronized
    case unavailable
    case conflict
    case failed(String)
}

/// User edits and known server anchors determine cloud reconciliation.
public nonisolated enum ScheduleCacheReconciliationDecision: Equatable {
    case applyRemote
    case uploadLocal
    case noChange
}

public nonisolated enum ScheduleCacheReconciliationGuide {
    public static func decision(
        localHasUnpushedChanges: Bool,
        localUpdatedAt: Date,
        remoteUpdatedAt: Date,
        allowsRemoteApply: Bool
    ) -> ScheduleCacheReconciliationDecision {
        if allowsRemoteApply, !localHasUnpushedChanges || remoteUpdatedAt > localUpdatedAt {
            return .applyRemote
        }
        if localHasUnpushedChanges, localUpdatedAt > remoteUpdatedAt {
            return .uploadLocal
        }
        return .noChange
    }

    public static func hasConcurrentChanges(
        localHasUnpushedChanges: Bool,
        localAnchorRecordTag: String,
        remoteRecordTag: String
    ) -> Bool {
        guard localHasUnpushedChanges else { return false }
        guard !localAnchorRecordTag.isEmpty, !remoteRecordTag.isEmpty else {
            return true
        }
        return localAnchorRecordTag != remoteRecordTag
    }
}

/// Versioned envelope keeps older-client reads distinct from the local cache format.
nonisolated struct ScheduleCloudSyncEnvelope: Codable {
    let schemaVersion: Int
    // Keep the timestamp nested so legacy decoders treat this as a distinct payload format.
    let payload: Payload

    static let currentSchemaVersion = 3

    nonisolated struct Payload: Codable, Sendable {
        let updatedAt: Date
        let state: ScheduleCloudSyncState
    }
}

nonisolated struct DecodedScheduleCloudCache {
    let cache: ScheduleCache
    let requiresPayloadMigration: Bool
}
