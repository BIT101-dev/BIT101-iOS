import Foundation
import ScheduleDomain
import StorageCore
import TransportCore
import os

public actor ScheduleCloudSyncManager {
    typealias CloudAccountContext = ScheduleCloudAccount
    let local: ScheduleCloudLocalStore
    let transport: any ScheduleCloudTransport
    let presentConflict: ScheduleCloudConflictPresenter
    let reportStatus: @MainActor @Sendable (ScheduleCloudAccount, ScheduleCloudSyncStatus) -> Void
    var reportedStatus: (ScheduleCloudAccount, ScheduleCloudSyncStatus)?

    public init(
        local: ScheduleCloudLocalStore, transport: any ScheduleCloudTransport,
        presentConflict: @escaping ScheduleCloudConflictPresenter,
        reportStatus:
            @escaping @MainActor @Sendable (ScheduleCloudAccount, ScheduleCloudSyncStatus) -> Void =
            { _, _ in }
    ) {
        self.local = local
        self.transport = transport
        self.presentConflict = presentConflict
        self.reportStatus = reportStatus
    }

    struct LocalCloudState {
        let cache: ScheduleCache
        let account: CloudAccountContext
    }

    struct PendingLocalCache {
        let account: CloudAccountContext
    }

    struct PendingCloudConflict {
        let localCache: ScheduleCache
        let remoteCache: ScheduleCache
        let requiresPayloadMigration: Bool
        let account: CloudAccountContext
        let remoteModifiedAt: Date
        let remoteRecordTag: String
        let signature: String
    }

    let recordType = "ScheduleCacheSyncRecord"
    let logger = Logger(subsystem: "BIT101", category: "ScheduleCloudSync")
    let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    var pendingLocalCache: PendingLocalCache?
    enum Phase { case idle, pushing, reconciling }
    var phase = Phase.idle
    var isPushingLocalCache: Bool { phase == .pushing }
    var isReconciling: Bool { phase == .reconciling }
    var needsReconciliation = false
    var pendingCloudConflicts: [String: PendingCloudConflict] = [:]
    var promptedConflictSignatures: Set<String> = []

    public func refreshFromCloudIfNeeded() async {
        guard let localState = await currentLocalCloudState() else {
            logDebug("skip refresh: iCloud sync disabled")
            return
        }
        await reconcile(
            localCache: localState.cache,
            account: localState.account,
            allowCloudApply: true
        )
    }

    public func reconcileAfterEnabling() async {
        logDebug("reconcile after enabling")
        await refreshFromCloudIfNeeded()
    }

    public func pushLatestCache() async {
        guard let localState = await currentLocalCloudState() else {
            logDebug("skip push: iCloud sync disabled")
            return
        }
        pendingLocalCache = PendingLocalCache(account: localState.account)
        guard !isPushingLocalCache, !isReconciling else { return }

        phase = .pushing
        defer {
            phase = .idle
            queueReconciliation()
        }
        while let pendingLocalCache {
            self.pendingLocalCache = nil
            let account = pendingLocalCache.account
            guard !Task.isCancelled,
                await local.currentAccount() == account,
                await hasAvailableCloudAccount(for: account),
                let latestState = await currentLocalCloudState(matching: account)
            else {
                if Task.isCancelled {
                    await resetCancelledSyncStatusIfNeeded(for: account)
                    return
                }
                continue
            }
            await publishStatus(.syncing, for: account)
            do {
                try await uploadAndReport(
                    remoteWith: latestState.cache,
                    account: account,
                    expectedLocalUpdatedAt: latestState.cache.updatedAt
                )
                if Task.isCancelled {
                    await resetCancelledSyncStatusIfNeeded(for: account)
                    return
                }
                await finishStatus(for: account)
            } catch {
                if Task.isCancelled || TaskCancellation.matches(error) {
                    await resetCancelledSyncStatusIfNeeded(for: account)
                    if Task.isCancelled { return }
                    continue
                }
                await publishStatus(.failed(error.localizedDescription), for: account)
                logError("push latest local cache failed: \(error.localizedDescription)")
            }
        }
    }

    func queueReconciliation() {
        guard needsReconciliation, !isReconciling, !isPushingLocalCache else { return }
        needsReconciliation = false
        Task { await self.refreshFromCloudIfNeeded() }
    }

    func reconcile(
        localCache: ScheduleCache,
        account: CloudAccountContext,
        allowCloudApply: Bool
    ) async {
        guard !isReconciling, !isPushingLocalCache else {
            needsReconciliation = true
            return
        }
        phase = .reconciling
        defer {
            phase = .idle
            queueReconciliation()
            if pendingLocalCache != nil {
                Task { await self.pushLatestCache() }
            }
        }
        guard localCache.iCloudSyncEnabled,
            !Task.isCancelled,
            await local.currentAccount() == account,
            await hasAvailableCloudAccount(for: account),
            !Task.isCancelled
        else { return }

        await publishStatus(.syncing, for: account)
        await performReconciliation(
            localCache: localCache, account: account, allowCloudApply: allowCloudApply)
        if Task.isCancelled {
            await resetCancelledSyncStatusIfNeeded(for: account)
            return
        }
        await finishStatus(for: account)
    }

    func performReconciliation(
        localCache: ScheduleCache, account: CloudAccountContext, allowCloudApply: Bool
    ) async {
        logDebug(
            """
            reconcile start record=\(account.recordName) localUpdatedAt=\
            \(debugDate(localCache.updatedAt)) allowCloudApply=\(allowCloudApply)
            """
        )

        do {
            let remoteRecord = try await transport.record(named: account.recordName)
            guard let currentLocalState = await currentLocalCloudState(matching: account) else {
                if Task.isCancelled { await resetCancelledSyncStatusIfNeeded(for: account) }
                return
            }
            guard
                let decodedRemote = decodeCache(
                    from: remoteRecord,
                    account: account
                )
            else {
                await publishStatus(.failed("云端日程数据需要更新后重试。"), for: account)
                logError(
                    "reconcile abort: remote payload decode failed record=\(account.recordName)")
                return
            }
            let remoteCache = decodedRemote.cache
            let remoteModifiedAt = remoteRecord.modificationDate ?? remoteCache.cloudSyncAnchorAt
            let remoteRecordTag = remoteRecord.recordChangeTag ?? ""

            if !decodedRemote.requiresPayloadMigration,
                try ScheduleCloudSyncState.matches(currentLocalState.cache, remoteCache)
            {
                await persistCloudSyncState(
                    remoteModifiedAt,
                    recordTag: remoteRecordTag,
                    account: account,
                    anchor: remoteCache,
                    expectedLocalUpdatedAt: currentLocalState.cache.updatedAt
                )
                return
            }

            if !currentLocalState.cache.applyingCloudSyncState(from: remoteCache)
                .hasSupportedCourseSections
            {
                await enqueueCloudConflict(
                    localCache: currentLocalState.cache, remoteCache: remoteCache,
                    requiresPayloadMigration: decodedRemote.requiresPayloadMigration,
                    account: account,
                    remoteModifiedAt: remoteModifiedAt, remoteRecordTag: remoteRecordTag)
                return
            }

            if ScheduleCacheReconciliationGuide.hasConcurrentChanges(
                localHasUnpushedChanges: currentLocalState.cache.hasUnpushedCloudChanges,
                localAnchorRecordTag: currentLocalState.cache.cloudSyncAnchorRecordTag,
                remoteRecordTag: remoteRecordTag
            ) {
                if try await mergeConcurrentChanges(
                    localCache: currentLocalState.cache, remoteCache: remoteCache,
                    record: remoteRecord, account: account)
                {
                    return
                }
                await enqueueCloudConflict(
                    localCache: currentLocalState.cache,
                    remoteCache: remoteCache,
                    requiresPayloadMigration: decodedRemote.requiresPayloadMigration,
                    account: account,
                    remoteModifiedAt: remoteModifiedAt,
                    remoteRecordTag: remoteRecordTag
                )
                return
            }

            logDebug(
                """
                reconcile fetched remoteUpdatedAt=\(debugDate(remoteCache.updatedAt)) localUpda\
                tedAt=\(debugDate(currentLocalState.cache.updatedAt))
                """
            )

            switch ScheduleCacheReconciliationGuide.decision(
                localHasUnpushedChanges: currentLocalState.cache.hasUnpushedCloudChanges,
                localUpdatedAt: currentLocalState.cache.updatedAt,
                remoteUpdatedAt: remoteCache.updatedAt,
                allowsRemoteApply: allowCloudApply
            ) {
            case .applyRemote:
                logDebug("applying remote cache to local")
                let didApply = await applyRemoteCacheIfCurrent(
                    remoteCache,
                    account: account,
                    expectedLocalUpdatedAt: currentLocalState.cache.updatedAt
                )
                if !didApply, reportedStatus?.1 == .syncing {
                    await publishStatus(.pending, for: account)
                }
                if didApply, decodedRemote.requiresPayloadMigration {
                    await pushLatestCache()
                }
                return
            case .uploadLocal:
                logDebug("local cache newer than remote; uploading local copy")
                do {
                    try await uploadAndReport(
                        remoteWith: currentLocalState.cache,
                        account: account,
                        expectedLocalUpdatedAt: currentLocalState.cache.updatedAt
                    )
                } catch {
                    await handleSyncFailure(
                        error, for: account, context: "reconcile local upload failed")
                }
            case .noChange:
                logDebug("reconcile: timestamps match")
                if decodedRemote.requiresPayloadMigration {
                    do {
                        try await uploadAndReport(
                            remoteWith: currentLocalState.cache,
                            account: account,
                            expectedLocalUpdatedAt: currentLocalState.cache.updatedAt
                        )
                    } catch {
                        await handleSyncFailure(
                            error, for: account, context: "legacy payload migration failed")
                    }
                }
            }
        } catch let error as ScheduleCloudTransportError {
            if error == .unknownItem {
                logDebug("remote record unavailable (\(error)); uploading initial local cache")
                guard let currentLocalState = await currentLocalCloudState(matching: account) else {
                    if Task.isCancelled { await resetCancelledSyncStatusIfNeeded(for: account) }
                    return
                }
                var initialUpload = currentLocalState.cache
                if initialUpload.updatedAt == .distantPast {
                    initialUpload.updatedAt = Date()
                }
                do {
                    try await uploadAndReport(
                        remoteWith: initialUpload,
                        account: account,
                        expectedLocalUpdatedAt: currentLocalState.cache.updatedAt
                    )
                } catch {
                    await handleSyncFailure(
                        error, for: account, context: "initial upload after unknownItem failed")
                }
            } else {
                await publishStatus(.failed(error.localizedDescription), for: account)
                logError("reconcile cloud error: \(error.localizedDescription)")
            }
        } catch {
            await handleSyncFailure(error, for: account, context: "reconcile failed")
        }
    }

    func enqueueCloudConflict(
        localCache: ScheduleCache,
        remoteCache: ScheduleCache,
        requiresPayloadMigration: Bool,
        account: CloudAccountContext,
        remoteModifiedAt: Date,
        remoteRecordTag: String
    ) async {
        guard !Task.isCancelled, await local.currentAccount() == account else { return }
        await publishStatus(.conflict, for: account)
        guard !Task.isCancelled else { return }
        let signature = [
            account.accountIdentifier,
            String(account.generation),
            String(account.cloudGeneration),
            String(localCache.updatedAt.timeIntervalSince1970.bitPattern),
            remoteRecordTag,
        ].joined(separator: "-")
        if pendingCloudConflicts[account.accountIdentifier]?.signature != signature {
            pendingCloudConflicts[account.accountIdentifier] = PendingCloudConflict(
                localCache: localCache,
                remoteCache: remoteCache,
                requiresPayloadMigration: requiresPayloadMigration,
                account: account,
                remoteModifiedAt: remoteModifiedAt,
                remoteRecordTag: remoteRecordTag,
                signature: signature
            )
        }
        guard promptedConflictSignatures.insert(signature).inserted else { return }

        await presentConflict(
            account,
            .init(
                signature: signature,
                hasCommonAnchor: localCache.syncData.cloudSyncAnchorUserState != nil)
        ) { resolution in
            if let resolution {
                await self.resolveCloudConflict(
                    accountIdentifier: account.accountIdentifier,
                    signature: signature,
                    resolution: resolution
                )
            } else {
                await self.dismissConflictPrompt(
                    accountIdentifier: account.accountIdentifier, signature: signature)
            }
        }
    }

    func dismissConflictPrompt(accountIdentifier: String, signature: String) {
        if pendingCloudConflicts[accountIdentifier]?.signature == signature {
            pendingCloudConflicts[accountIdentifier] = nil
        }
        promptedConflictSignatures.remove(signature)
    }

    func resolveCloudConflict(
        accountIdentifier: String,
        signature: String,
        resolution: ScheduleCacheConflictResolution
    ) async {
        guard let conflict = pendingCloudConflicts[accountIdentifier],
            conflict.signature == signature
        else {
            promptedConflictSignatures.remove(signature)
            return
        }
        guard let currentLocalState = await currentLocalCloudState(matching: conflict.account)
        else {
            dismissConflictPrompt(accountIdentifier: accountIdentifier, signature: signature)
            return
        }
        guard currentLocalState.cache.updatedAt == conflict.localCache.updatedAt else {
            pendingCloudConflicts[accountIdentifier] = nil
            promptedConflictSignatures.remove(signature)
            await refreshFromCloudIfNeeded()
            return
        }

        do {
            let currentRemoteRecord = try await transport.record(named: conflict.account.recordName)
            guard
                let currentRemote = decodeCache(
                    from: currentRemoteRecord,
                    account: conflict.account
                )
            else { throw CocoaError(.coderReadCorrupt) }
            let currentRemoteCache = currentRemote.cache
            let currentRemoteModifiedAt =
                currentRemoteRecord.modificationDate
                ?? currentRemoteCache.cloudSyncAnchorAt
            let currentRemoteRecordTag = currentRemoteRecord.recordChangeTag ?? ""
            guard currentRemoteModifiedAt == conflict.remoteModifiedAt,
                currentRemoteRecordTag == conflict.remoteRecordTag
            else {
                pendingCloudConflicts[accountIdentifier] = nil
                promptedConflictSignatures.remove(signature)
                await reconcile(
                    localCache: currentLocalState.cache,
                    account: conflict.account,
                    allowCloudApply: true
                )
                return
            }
        } catch {
            promptedConflictSignatures.remove(signature)
            await handleSyncFailure(
                error,
                for: conflict.account,
                context: "cloud conflict resolution could not verify the remote version"
            )
            return
        }

        do {
            var cache = currentLocalState.cache
            if let anchor = cache.syncData.cloudSyncAnchorUserState {
                guard
                    let merged = try ScheduleCloudStateMerge.merge(
                        local: ScheduleCloudSyncState(cache: cache),
                        remote: ScheduleCloudSyncState(cache: conflict.remoteCache),
                        anchor: anchor, resolution: resolution)
                else { throw CocoaError(.coderReadCorrupt) }
                var candidate = cache
                merged.apply(to: &candidate)
                if candidate.isValidForPersistence {
                    cache = candidate
                } else if resolution == .useCloud {
                    cache = cache.applyingCloudSyncState(from: conflict.remoteCache)
                }
            } else if resolution == .useCloud {
                cache = cache.applyingCloudSyncState(from: conflict.remoteCache)
            }
            guard cache.hasSupportedCourseSections else {
                promptedConflictSignatures.remove(signature)
                await publishStatus(
                    .failed("iCloud 节次时间表与本机课程存在差异，请重新同步学校课表后重试，或选择保留本机版本。"), for: conflict.account)
                return
            }
            let containsLocalChanges = try !ScheduleCloudSyncState.matches(
                cache, conflict.remoteCache)
            let needsUpload =
                resolution == .keepLocal || conflict.requiresPayloadMigration
                || containsLocalChanges
            cache.cloudSyncAnchorAt = conflict.remoteModifiedAt
            cache.cloudSyncAnchorRecordTag = conflict.remoteRecordTag
            cache.syncData.cloudSyncAnchorUserState = try ScheduleCloudStateMerge.anchor(
                for: conflict.remoteCache)
            cache.hasUnpushedCloudChanges = needsUpload
            cache.updatedAt =
                needsUpload
                ? ScheduleCacheTimestamp.next(
                    after: max(cache.updatedAt, conflict.remoteModifiedAt), now: Date())
                : max(cache.updatedAt, conflict.remoteCache.updatedAt)
            try Task.checkCancellation()
            guard
                await local.save(
                    cache, needsUpload ? .cloudAnchor : .cloud, conflict.account,
                    currentLocalState.cache.updatedAt)
            else {
                promptedConflictSignatures.remove(signature)
                await publishStatus(.failed("日程同步状态保存失败，请重试同步。"), for: conflict.account)
                return
            }
            pendingCloudConflicts[accountIdentifier] = nil
            promptedConflictSignatures.remove(signature)
            if needsUpload {
                await pushLatestCache()
            } else {
                await publishStatus(.synchronized, for: conflict.account)
            }
        } catch {
            promptedConflictSignatures.remove(signature)
            await handleSyncFailure(
                error, for: conflict.account, context: "cloud conflict resolution failed")
        }
    }
}
