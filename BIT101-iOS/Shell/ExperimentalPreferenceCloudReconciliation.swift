import CloudKit
import Combine
import CommunityCore
import CommunityPersistence
import Foundation
import Observation
import ScoreDomain
import ScoreInfrastructure
import StorageCore
import TransportCore
import os

@MainActor
extension ExperimentalPreferenceCloudSync {
    /// 显式恢复业务设置时重建所属账号的派生合并参照。
    func recoverPreferences(
        in domain: ExperimentalPreferenceSyncDomain, for owner: AppStorageSession
    ) {
        guard owner == stores.currentSession(), synchronizedDomains.contains(domain),
            localSnapshotIsReadable(domain)
        else { return }
        switch domain {
        case .appSettings:
            recordPreferences(
                AppSettingsSyncPayload(snapshot: settings.snapshot), domain: domain,
                replacingEnvelope: true)
        case .scoreFilters:
            recordPreferences(
                stores.scoreFilterPreferences.load() ?? ScoreFilterPreferenceSnapshot(),
                domain: domain, replacingEnvelope: true)
        case .scoreCache, .galleryMessageRead: break
        }
    }

    func recordPreferences<Payload: Codable & Equatable>(
        _ payload: Payload, domain: ExperimentalPreferenceSyncDomain,
        replacingEnvelope: Bool = false
    ) {
        do {
            let previous: ExperimentalPreferenceSyncEnvelope<Payload>?
            if replacingEnvelope {
                previous = nil
            } else {
                previous = try localPreferenceEnvelope(for: domain)
            }
            let value = try PreferenceFieldMerge.recording(
                payload, previous: previous, at: nextLocalUpdatedAt(for: domain))
            try storePreferenceEnvelope(value, for: domain)
            setLocalUpdatedAt(value.updatedAt, for: domain)
            clearPreferenceError(domain)
            guard isEnabled else { return }
            scheduleReconciliation(for: [domain])
        } catch { reportPreferenceError(error, domain: domain) }
    }

    func reconcilePreferences<Payload: Codable & Equatable & Sendable>(
        _ payload: Payload, domain: ExperimentalPreferenceSyncDomain, apply: (Payload) -> Bool
    ) async {
        let owner = stores.currentSession()
        let generation = currentGeneration
        let version = localUpdatedAt(for: domain)
        do {
            let stored: ExperimentalPreferenceSyncEnvelope<Payload>? = try localPreferenceEnvelope(
                for: domain)
            let local =
                try stored
                ?? PreferenceFieldMerge.recording(
                    payload, previous: nil, at: localUpdatedAt(for: domain) ?? .distantPast)
            let cloud: RemoteSnapshot<Payload> = try await remoteSnapshot(for: domain)
            let remote = cloud.envelope
            try requireCurrent(owner: owner, generation: generation)
            guard localUpdatedAt(for: domain) == version else {
                scheduleReconciliation(for: [domain])
                return
            }
            let merged = try remote.map { try PreferenceFieldMerge.merging(local, $0) } ?? local
            if merged.payload != payload, !apply(merged.payload) {
                throw PreferenceSyncRecordError.localWriteFailed
            }
            try storePreferenceEnvelope(merged, for: domain)
            setLocalUpdatedAt(merged.updatedAt, for: domain)
            clearPreferenceError(domain)
            if remote?.payload != merged.payload || remote?.fieldUpdatedAt != merged.fieldUpdatedAt
                || remote?.additionalFields != merged.additionalFields
            {
                await upload(merged, domain: domain, remote: cloud)
            }
        } catch { reportPreferenceError(error, domain: domain) }
    }

    func reconcileMessages() async {
        do {
            let domain = ExperimentalPreferenceSyncDomain.galleryMessageRead
            let owner = stores.currentSession()
            let generation = currentGeneration
            let version = localUpdatedAt(for: domain)
            guard await stores.communityMessages.prepareSnapshot() else {
                throw PreferenceSyncRecordError.invalidStoredValue
            }
            try requireCurrent(owner: owner, generation: generation)
            let local = stores.communityMessages.syncSnapshot()
            let cloud: RemoteSnapshot<GalleryMessageReadSnapshot> = try await remoteSnapshot(
                for: domain)
            let remote = cloud.envelope
            try requireCurrent(owner: owner, generation: generation)
            guard localUpdatedAt(for: domain) == version else {
                scheduleReconciliation(for: [domain])
                return
            }
            let merged = remote.map { local.mergingReadState($0.payload) } ?? local
            if merged != local, !(await stores.communityMessages.applySyncedSnapshot(merged)) {
                throw PreferenceSyncRecordError.localWriteFailed
            }
            try requireCurrent(owner: owner, generation: generation)
            let updatedAt = max(
                localUpdatedAt(for: domain) ?? .distantPast, remote?.updatedAt ?? .distantPast)
            setLocalUpdatedAt(updatedAt, for: domain)
            clearPreferenceError(domain)
            if remote?.payload != merged {
                await upload(payload: merged, domain: domain, updatedAt: updatedAt, remote: cloud)
            }
        } catch { reportPreferenceError(error, domain: .galleryMessageRead) }
    }

    func localPreferenceEnvelope<Payload: Codable>(
        for domain: ExperimentalPreferenceSyncDomain
    ) throws -> ExperimentalPreferenceSyncEnvelope<Payload>? {
        guard let stored = defaults.object(forKey: preferenceEnvelopeKey(for: domain)) else {
            return nil
        }
        guard let data = stored as? Data else { throw PreferenceSyncRecordError.invalidStoredValue }
        return try JSONDecoder().decode(
            ExperimentalPreferenceSyncEnvelope<Payload>.self, from: data)
    }

    func storePreferenceEnvelope<Payload: Codable>(
        _ value: ExperimentalPreferenceSyncEnvelope<Payload>,
        for domain: ExperimentalPreferenceSyncDomain
    ) throws {
        defaults.set(try JSONEncoder().encode(value), forKey: preferenceEnvelopeKey(for: domain))
    }

    func preferenceEnvelopeKey(for domain: ExperimentalPreferenceSyncDomain) -> String {
        """
        experimental.preference-cloud-sync.local-envelope.\(localAccountIdentifier).\
        \(domain.rawValue)
        """
    }

    func reportPreferenceError(_ error: Error, domain: ExperimentalPreferenceSyncDomain) {
        guard !TaskCancellation.matches(error), !Task.isCancelled else { return }
        syncIssue =
            (error as? PreferenceSyncRecordError)?.errorDescription
            ?? (error as? ScoreSyncEncryptionError)?.errorDescription
            ?? (error as? ScoreCacheReadError)?.errorDescription
            ?? (error as? ScoreCacheWriteError)?.errorDescription
            ?? "偏好同步数据处理失败，原始记录已保留。请联系维护者恢复记录后重试。"
        syncIssueDomain = domain
        Self.logger.error(
            """
            Preference merge failed domain=\(domain.rawValue, privacy: .public) error=\
            \(String(describing: error), privacy: .public)
            """
        )
    }

    func clearPreferenceError(_ domain: ExperimentalPreferenceSyncDomain) {
        if syncIssueDomain == domain {
            syncIssue = legacyRecordIssues[domain]
            if syncIssue == nil { syncIssueDomain = nil }
        }
    }

    func reconcileScore(localPayload: ScoreCacheSyncPayload, session: AppStorageSession)
        async
    {
        let domain = ExperimentalPreferenceSyncDomain.scoreCache
        let owner = stores.currentSession()
        let generation = currentGeneration
        let version = localUpdatedAt(for: domain)
        let observedRemote = scoreCloudData()
        do {
            let cloud: RemoteSnapshot<ScoreCacheSyncPayload> = try await remoteSnapshot(for: domain)
            let remote = cloud.envelope
            try requireCurrent(owner: owner, generation: generation)
            guard stores.scoreSession() == session, localUpdatedAt(for: domain) == version else {
                scheduleReconciliation(for: [domain])
                return
            }
            var localVersion = version
            if pendingScoreMutation?.updatedAt == version && version != nil
                && pendingScoreMutation?.remoteSnapshot == observedRemote
                || version == nil
                    && (remote == nil
                        || !localPayload.rows.isEmpty && remote?.payload.rows.isEmpty != false)
            {
                let timestamp = nextLocalUpdatedAt(for: domain, remoteUpdatedAt: remote?.updatedAt)
                localVersion = timestamp
                setLocalUpdatedAt(timestamp, for: domain)
                if var pending = pendingScoreMutation {
                    pending.updatedAt = timestamp
                    pendingScoreMutation = pending
                }
            }
            switch ExperimentalPreferenceSyncGuide.decision(
                localUpdatedAt: localVersion, remoteUpdatedAt: remote?.updatedAt)
            {
            case .applyRemote:
                guard let remote,
                    try await stores.scoreCache.applySynced(
                        remote.payload, for: session, replacing: localPayload)
                else { return }
                try requireCurrent(owner: owner, generation: generation)
                guard stores.scoreSession() == session, localUpdatedAt(for: domain) == localVersion
                else { return }
                setLocalUpdatedAt(remote.updatedAt, for: domain)
                pendingScoreMutation = nil
                clearPreferenceError(domain)
            case .uploadLocal:
                guard let localVersion else { return }
                await upload(
                    payload: localPayload, domain: domain, updatedAt: localVersion, remote: cloud)
            case .noChange:
                clearPreferenceError(domain)
            }
        } catch { reportPreferenceError(error, domain: domain) }
    }

    func upload<Payload: Codable & Sendable>(
        payload: Payload,
        domain: ExperimentalPreferenceSyncDomain,
        updatedAt: Date,
        remote: RemoteSnapshot<Payload>
    ) async {
        await upload(
            ExperimentalPreferenceSyncEnvelope(
                updatedAt: updatedAt, payload: payload,
                additionalFields: remote.envelope?.additionalFields ?? [:]), domain: domain,
            remote: remote)
    }

    func upload<Payload: Codable & Sendable>(
        _ envelope: ExperimentalPreferenceSyncEnvelope<Payload>,
        domain: ExperimentalPreferenceSyncDomain,
        remote: RemoteSnapshot<Payload>
    ) async {
        guard isEnabled, !Task.isCancelled else { return }
        let owner = stores.currentSession()
        let generation = currentGeneration
        let version = localUpdatedAt(for: domain)
        let key = remote.key
        let data: Data
        do {
            guard cloudValues(for: Array(remote.records.keys)) == remote.records else {
                scheduleReconciliation(for: [domain])
                return
            }
            data = try await encodeCloudEnvelope(envelope, domain: domain)
            try requireCurrent(owner: owner, generation: generation)
            guard localUpdatedAt(for: domain) == version else {
                scheduleReconciliation(for: [domain])
                return
            }
        } catch {
            reportPreferenceError(error, domain: domain)
            return
        }

        let values = cloudStore.dictionaryRepresentation
        guard cloudValues(for: Array(remote.records.keys), in: values) == remote.records else {
            scheduleReconciliation(for: [domain])
            return
        }
        guard fitsCloudStore(data, replacing: key, values: values) else {
            let label = domain == .scoreCache ? "成绩缓存" : "偏好数据"
            syncIssue = "BIT101 的 iCloud 同步记录达到应用容量上限，\(label)保留在本机。可在课程表设置中清理云端偏好记录，再开启偏好同步。"
            syncIssueDomain = domain
            Self.logger.error(
                """
                iCloud payload exceeds available quota domain=\
                \(domain.rawValue, privacy: .public) bytes=\(data.count)
                """
            )
            return
        }

        cloudStore.set(data, forKey: key)
        guard cloudStore.data(forKey: key) == data else {
            syncIssue = "iCloud 写入暂时失败，数据保留在本机。请稍后重试。"
            syncIssueDomain = domain
            return
        }
        if synchronizeCloudStore() {
            if domain == .scoreCache, pendingScoreMutation?.updatedAt == version {
                pendingScoreMutation = nil
            }
            clearPreferenceError(domain)
        }
    }

    @discardableResult
    func synchronizeCloudStore() -> Bool {
        let failure = "iCloud 同步暂时失败，数据保留在本机。请稍后重试。"
        guard cloudStore.synchronize() else {
            syncIssue = failure
            syncIssueDomain = nil
            return false
        }
        if syncIssue == failure { syncIssue = nil }
        return true
    }

    func encodeCloudEnvelope<Payload: Codable & Sendable>(
        _ envelope: ExperimentalPreferenceSyncEnvelope<Payload>,
        domain: ExperimentalPreferenceSyncDomain
    ) async throws -> Data {
        let seal =
            domain == .scoreCache
            ? try scoreEncryption.prepareSeal(account: accountIdentifier) : nil
        return try await PreferenceCloudPayloadCodec.encode(envelope, seal: seal)
    }

    func decodeScoreCloudEnvelope<Payload: Codable>(_ type: Payload.Type, from data: Data) throws
        -> Payload
    {
        let value = try ScoreCacheSyncPayloadCodec.decode(
            type, from: scoreEncryption.open(data, account: accountIdentifier))
        try scoreEncryption.acceptReceivedKey(from: data, account: accountIdentifier)
        return value
    }

    func cloudValues(for keys: [String], in stored: [String: Any]? = nil) -> [String:
        CloudValue]
    {
        let stored = stored ?? cloudStore.dictionaryRepresentation
        return Dictionary(
            uniqueKeysWithValues: keys.map { key in
                let value: CloudValue
                if let data = stored[key] as? Data {
                    value = .data(data)
                } else {
                    value = stored[key] == nil ? .missing : .invalid
                }
                return (key, value)
            })
    }

    func remoteSnapshot<Payload: Codable & Sendable>(
        for domain: ExperimentalPreferenceSyncDomain
    ) async throws -> RemoteSnapshot<Payload> {
        let key = cloudKey(for: domain)
        let keys = cloudKeys(for: domain)
        let legacyKey = keys[1]
        var records = cloudValues(for: keys)
        legacyRecordIssues.removeValue(forKey: domain)
        let selectedKey = records[key] == .missing ? legacyKey : key
        if records[selectedKey] == .missing {
            return RemoteSnapshot(envelope: nil, key: key, records: records)
        }
        guard case .data(let data)? = records[selectedKey] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let owner = stores.currentSession()
        let generation = currentGeneration
        let open =
            domain == .scoreCache
            ? try scoreEncryption.prepareOpen(data, account: accountIdentifier)
            : { @Sendable in data }
        var envelope = try await PreferenceCloudPayloadCodec.decode(Payload.self, open: open)
        try requireCurrent(owner: owner, generation: generation)
        guard cloudValues(for: keys) == records else {
            scheduleReconciliation(for: [domain])
            throw CancellationError()
        }
        if domain == .scoreCache {
            try scoreEncryption.acceptReceivedKey(from: data, account: accountIdentifier)
        }
        if syncIssueDomain == domain,
            syncIssue == ScoreSyncEncryptionError.keyPending.errorDescription
        {
            syncIssue = nil
            syncIssueDomain = nil
        }
        var mergedLegacy = false
        if selectedKey != legacyKey, case .data(let legacy)? = records[legacyKey] {
            do {
                let openLegacy =
                    domain == .scoreCache
                    ? try scoreEncryption.prepareOpen(legacy, account: accountIdentifier)
                    : { @Sendable in legacy }
                let older = try await PreferenceCloudPayloadCodec.decode(
                    Payload.self, open: openLegacy)
                try requireCurrent(owner: owner, generation: generation)
                guard cloudValues(for: keys) == records else {
                    scheduleReconciliation(for: [domain])
                    throw CancellationError()
                }
                switch domain {
                case .appSettings, .scoreFilters:
                    envelope = try PreferenceFieldMerge.merging(envelope, older)
                case .scoreCache:
                    if older.updatedAt > envelope.updatedAt { envelope = older }
                case .galleryMessageRead:
                    guard let current = envelope.payload as? GalleryMessageReadSnapshot,
                        let previous = older.payload as? GalleryMessageReadSnapshot,
                        let payload = current.mergingReadState(previous) as? Payload
                    else { throw PreferenceSyncRecordError.invalidStoredValue }
                    envelope = ExperimentalPreferenceSyncEnvelope(
                        updatedAt: max(envelope.updatedAt, older.updatedAt), payload: payload)
                }
                mergedLegacy = true
            } catch {
                try requireCurrent(owner: owner, generation: generation)
                if TaskCancellation.matches(error) { throw error }
                legacyRecordIssues[domain] = "当前偏好同步继续运行。历史记录已保留，等待恢复后合并。"
            }
        } else if selectedKey != legacyKey, records[legacyKey] == .invalid {
            legacyRecordIssues[domain] = "当前偏好同步继续运行。历史记录已保留，等待恢复后合并。"
        }
        if selectedKey == legacyKey || mergedLegacy
            || (domain == .scoreCache && !ScoreCacheSyncEncryption.isEncrypted(data))
        {
            let migrated = try await encodeCloudEnvelope(envelope, domain: domain)
            try requireCurrent(owner: owner, generation: generation)
            let values = cloudStore.dictionaryRepresentation
            guard cloudValues(for: keys, in: values) == records else {
                scheduleReconciliation(for: [domain])
                throw CancellationError()
            }
            if fitsCloudStore(migrated, replacing: key, values: values) {
                cloudStore.set(migrated, forKey: key)
                if cloudStore.data(forKey: key) == migrated {
                    records[key] = .data(migrated)
                    if synchronizeCloudStore(), selectedKey == legacyKey || mergedLegacy {
                        cloudStore.set(nil, forKey: legacyKey)
                        records[legacyKey] = .missing
                        synchronizeCloudStore()
                    }
                }
            }
        }
        try requireCurrent(owner: owner, generation: generation)
        guard cloudValues(for: keys) == records else {
            scheduleReconciliation(for: [domain])
            throw CancellationError()
        }
        if let issue = legacyRecordIssues[domain] {
            syncIssue = issue
            syncIssueDomain = domain
        }
        return RemoteSnapshot(
            envelope: envelope, key: records[key] == .missing ? legacyKey : key, records: records)
    }

    func scoreCloudData(owner: AppStorageSession? = nil) -> Data? {
        let account = owner?.accountDirectoryName ?? accountIdentifier
        let domain = ExperimentalPreferenceSyncDomain.scoreCache.rawValue
        let keys = [
            "preference-sync.v2.\(account).\(domain)", "preference-sync.v1.\(account).\(domain)",
        ]
        let records = cloudValues(for: keys)
        var snapshot = Data()
        for key in keys {
            switch records[key] {
            case .missing: snapshot.append(0)
            case .invalid: snapshot.append(1)
            case .data(let data):
                snapshot.append(2)
                var length = UInt64(data.count).bigEndian
                withUnsafeBytes(of: &length) { snapshot.append(contentsOf: $0) }
                snapshot.append(data)
            case nil: return nil
            }
        }
        return snapshot
    }

    func requireCurrent(owner: AppStorageSession, generation: Generation) throws {
        try Task.checkCancellation()
        guard isEnabled, stores.currentSession() == owner, currentGeneration == generation else {
            throw CancellationError()
        }
    }

    func fitsCloudStore(
        _ newValue: Data, replacing key: String, values: [String: Any]? = nil
    ) -> Bool {
        let values = values ?? cloudStore.dictionaryRepresentation
        let alreadyExists = values[key] != nil
        let existingBytes = values.reduce(into: 0) { total, entry in
            guard entry.key != key else { return }
            total += Self.propertyListValueSize(entry.value)
        }
        return ExperimentalPreferenceCloudQuotaGuide.canStore(
            valueSize: newValue.count,
            existingValueBytes: existingBytes,
            existingKeyCount: values.count,
            replacingExistingKey: alreadyExists,
            keyUTF16Count: key.utf16.count
        )
    }

    nonisolated static func propertyListValueSize(_ value: Any) -> Int {
        if let data = value as? Data { return data.count }
        if let string = value as? String { return string.utf8.count }
        if value is NSNumber || value is Date { return 16 }
        if let values = value as? [Any] {
            return values.reduce(0) { $0 + propertyListValueSize($1) }
        }
        if let values = value as? [String: Any] {
            return values.reduce(0) { $0 + $1.key.utf8.count + propertyListValueSize($1.value) }
        }
        return 0
    }

}
