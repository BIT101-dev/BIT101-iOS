import Foundation
import ScheduleDomain
import StorageCore
import TransportCore
import os

extension ScheduleCloudSyncManager {
    func uploadAndReport(
        remoteWith cache: ScheduleCache, account: CloudAccountContext, expectedLocalUpdatedAt: Date?
    ) async throws {
        let saved = try await upsert(
            remoteWith: cache, account: account, expectedLocalUpdatedAt: expectedLocalUpdatedAt)
        if Task.isCancelled {
            await resetCancelledSyncStatusIfNeeded(for: account)
            return
        }
        if !saved, reportedStatus?.0 == account, reportedStatus?.1 == .syncing {
            await publishStatus(.pending, for: account)
        }
    }

    @discardableResult
    func upsert(
        remoteWith cache: ScheduleCache,
        account: CloudAccountContext,
        expectedLocalUpdatedAt: Date?
    ) async throws -> Bool {
        guard cache.iCloudSyncEnabled,
            !Task.isCancelled,
            await local.currentAccount() == account
        else { return false }

        logDebug(
            "upsert start record=\(account.recordName) updatedAt=\(debugDate(cache.updatedAt))")

        var record: ScheduleCloudRecord
        let alreadyVerifiedState: Bool
        do {
            record = try await transport.record(named: account.recordName)
            logDebug("upsert fetched existing remote record")
            if let outcome = try await resolveExistingRemoteRecord(
                record,
                cache: cache,
                account: account,
                expectedLocalUpdatedAt: expectedLocalUpdatedAt,
                publishDecodeFailure: true
            ) {
                return outcome
            }
            alreadyVerifiedState = true
        } catch let error as ScheduleCloudTransportError where error == .unknownItem {
            record = ScheduleCloudRecord(recordName: account.recordName, recordType: recordType)
            alreadyVerifiedState = false
            logDebug("upsert will create new remote record after fetch error code=\(error)")
        }

        return try await save(
            record,
            cache: cache,
            account: account,
            expectedLocalUpdatedAt: expectedLocalUpdatedAt,
            retryOnConflict: true,
            alreadyVerifiedCurrentState: alreadyVerifiedState
        )
    }

    func resolveExistingRemoteRecord(
        _ record: ScheduleCloudRecord,
        cache: ScheduleCache,
        account: CloudAccountContext,
        expectedLocalUpdatedAt: Date?,
        publishDecodeFailure: Bool
    ) async throws -> Bool? {
        guard let decodedRemote = decodeCache(from: record, account: account) else {
            if publishDecodeFailure {
                await publishStatus(.failed("云端日程数据需要更新后重试。"), for: account)
                logError("upsert abort: remote payload decode failed record=\(account.recordName)")
            } else {
                logError("upsert conflict resolution aborted: remote payload decode failed")
            }
            return false
        }
        let remoteCache = decodedRemote.cache
        guard await isCurrentCloudState(for: account, expectedUpdatedAt: expectedLocalUpdatedAt)
        else {
            return false
        }
        let remoteModifiedAt = record.modificationDate ?? remoteCache.cloudSyncAnchorAt
        let remoteRecordTag = record.recordChangeTag ?? ""
        let statesMatch = try ScheduleCloudSyncState.matches(cache, remoteCache)
        if !decodedRemote.requiresPayloadMigration, statesMatch {
            let persisted = await persistCloudSyncState(
                remoteModifiedAt,
                recordTag: remoteRecordTag,
                account: account,
                anchor: remoteCache,
                expectedLocalUpdatedAt: expectedLocalUpdatedAt ?? cache.updatedAt
            )
            return publishDecodeFailure ? persisted : true
        }
        guard cache.hasUnpushedCloudChanges || statesMatch else { return false }
        if ScheduleCacheReconciliationGuide.hasConcurrentChanges(
            localHasUnpushedChanges: cache.hasUnpushedCloudChanges,
            localAnchorRecordTag: cache.cloudSyncAnchorRecordTag,
            remoteRecordTag: remoteRecordTag
        ) {
            if try await mergeConcurrentChanges(
                localCache: cache, remoteCache: remoteCache,
                record: record, account: account)
            {
                return true
            }
            await enqueueCloudConflict(
                localCache: cache,
                remoteCache: remoteCache,
                requiresPayloadMigration: decodedRemote.requiresPayloadMigration,
                account: account,
                remoteModifiedAt: remoteModifiedAt,
                remoteRecordTag: remoteRecordTag
            )
            return false
        }
        guard cache.updatedAt > remoteCache.updatedAt || decodedRemote.requiresPayloadMigration
        else {
            logDebug("upsert skipped: remote cache is as new or newer")
            return false
        }
        return nil
    }

    func save(
        _ record: ScheduleCloudRecord,
        cache: ScheduleCache,
        account: CloudAccountContext,
        expectedLocalUpdatedAt: Date?,
        retryOnConflict: Bool,
        alreadyVerifiedCurrentState: Bool = false
    ) async throws -> Bool {
        if !alreadyVerifiedCurrentState {
            guard await isCurrentCloudState(for: account, expectedUpdatedAt: expectedLocalUpdatedAt)
            else {
                return false
            }
        }

        let payloadJSON = try encodeCache(cache)
        var record = record
        record.studentID = account.studentID
        record.updatedAt = cache.updatedAt
        record.payloadJSON = payloadJSON
        try record.validatePayloadSize()

        do {
            let savedRecord = try await transport.save(record)
            logDebug("upsert saved remote record successfully")
            if let modifiedAt = savedRecord.modificationDate {
                return await persistCloudSyncState(
                    modifiedAt,
                    recordTag: savedRecord.recordChangeTag ?? "",
                    account: account,
                    anchor: cache,
                    expectedLocalUpdatedAt: expectedLocalUpdatedAt ?? cache.updatedAt
                )
            }
            return true
        } catch let error as ScheduleCloudTransportError
            where retryOnConflict && error == .serverRecordChanged
        {
            logDebug("upsert conflict detected; refetching remote record")
            let currentRemoteRecord = try await transport.record(named: account.recordName)
            if let outcome = try await resolveExistingRemoteRecord(
                currentRemoteRecord,
                cache: cache,
                account: account,
                expectedLocalUpdatedAt: expectedLocalUpdatedAt,
                publishDecodeFailure: false
            ) {
                return outcome
            }
            return try await save(
                currentRemoteRecord,
                cache: cache,
                account: account,
                expectedLocalUpdatedAt: expectedLocalUpdatedAt,
                retryOnConflict: false,
                alreadyVerifiedCurrentState: true
            )
        }
    }

    func decodeCache(
        from record: ScheduleCloudRecord,
        account: CloudAccountContext
    ) -> DecodedScheduleCloudCache? {
        guard record.recordName == account.recordName, record.recordType == recordType,
            let storedStudentID = record.studentID,
            storedStudentID == account.studentID,
            let storedUpdatedAt = record.updatedAt,
            let payloadJSON = record.payloadJSON
        else { return nil }

        let payloadData = Data(payloadJSON.utf8)
        guard payloadData.count <= ScheduleCloudRecord.maximumDecodedPayloadBytes else {
            return nil
        }
        let cache: ScheduleCache
        let requiresPayloadMigration: Bool
        if let envelope = try? decoder.decode(ScheduleCloudSyncEnvelope.self, from: payloadData) {
            guard
                (2...ScheduleCloudSyncEnvelope.currentSchemaVersion).contains(
                    envelope.schemaVersion),
                envelope.payload.state.hasValidManualDDLEvents
            else { return nil }
            var projectedCache = ScheduleCache()
            envelope.payload.state.apply(to: &projectedCache)
            projectedCache.updatedAt = envelope.payload.updatedAt
            cache = projectedCache
            requiresPayloadMigration =
                envelope.schemaVersion < ScheduleCloudSyncEnvelope.currentSchemaVersion
        } else if let legacyCache = try? decoder.decode(ScheduleCache.self, from: payloadData) {
            var projectedCache = ScheduleCache()
            ScheduleCloudSyncState(cache: legacyCache).apply(to: &projectedCache)
            projectedCache.updatedAt = legacyCache.updatedAt
            cache = projectedCache
            requiresPayloadMigration = true
        } else {
            return nil
        }

        guard cache.isValidForPersistence else { return nil }
        var restoredCache = cache

        // JSON ISO-8601 can lose sub-second precision; keep the CloudKit date after validation.
        guard
            let restoredUpdatedAt = ScheduleCacheTimestamp.restored(
                recordDate: storedUpdatedAt,
                payloadDate: restoredCache.updatedAt,
                serverDate: record.modificationDate
            )
        else { return nil }
        restoredCache.updatedAt = restoredUpdatedAt
        restoredCache.cloudSyncAnchorAt = record.modificationDate ?? restoredUpdatedAt
        restoredCache.cloudSyncAnchorRecordTag = record.recordChangeTag ?? ""
        restoredCache.hasUnpushedCloudChanges = false
        return DecodedScheduleCloudCache(
            cache: restoredCache,
            requiresPayloadMigration: requiresPayloadMigration
        )
    }

    func mergeConcurrentChanges(
        localCache: ScheduleCache, remoteCache: ScheduleCache,
        record: ScheduleCloudRecord, account: CloudAccountContext
    ) async throws -> Bool {
        guard let anchor = localCache.syncData.cloudSyncAnchorUserState,
            let merged = try ScheduleCloudStateMerge.merge(
                local: ScheduleCloudSyncState(cache: localCache),
                remote: ScheduleCloudSyncState(cache: remoteCache), anchor: anchor)
        else { return false }
        var cache = localCache
        merged.apply(to: &cache)
        guard cache.hasSupportedCourseSections else { return false }
        cache.cloudSyncAnchorAt = remoteCache.cloudSyncAnchorAt
        cache.cloudSyncAnchorRecordTag = remoteCache.cloudSyncAnchorRecordTag
        cache.syncData.cloudSyncAnchorUserState = try ScheduleCloudStateMerge.anchor(
            for: remoteCache)
        cache.hasUnpushedCloudChanges = true
        cache.updatedAt = ScheduleCacheTimestamp.next(
            after: max(localCache.updatedAt, remoteCache.updatedAt), now: Date())
        guard !Task.isCancelled,
            await local.save(cache, .cloudAnchor, account, localCache.updatedAt),
            let current = await currentLocalCloudState(matching: account)
        else { return false }
        return try await save(
            record, cache: current.cache, account: account,
            expectedLocalUpdatedAt: current.cache.updatedAt, retryOnConflict: false,
            alreadyVerifiedCurrentState: true)
    }

    func hasAvailableCloudAccount(for account: CloudAccountContext) async -> Bool {
        do {
            try Task.checkCancellation()
            let available = try await transport.accountAvailable()
            try Task.checkCancellation()
            if !available { await publishStatus(.unavailable, for: account) }
            return available
        } catch {
            await handleSyncFailure(
                error, for: account, context: "cloud account status query failed")
            return false
        }
    }

    func handleSyncFailure(
        _ error: Error, for account: CloudAccountContext, context: String
    ) async {
        if Task.isCancelled || TaskCancellation.matches(error) {
            await resetCancelledSyncStatusIfNeeded(for: account)
            return
        }
        await publishStatus(.failed(error.localizedDescription), for: account)
        logError("\(context): \(error.localizedDescription)")
    }

    func resetCancelledSyncStatusIfNeeded(for account: CloudAccountContext) async {
        guard reportedStatus?.0 == account, reportedStatus?.1 == .syncing,
            await local.currentAccount() == account
        else { return }
        let result = await local.load(account.session)
        guard reportedStatus?.0 == account, reportedStatus?.1 == .syncing,
            await local.currentAccount() == account
        else { return }
        let nextStatus: ScheduleCloudSyncStatus =
            if case .loaded(let cache) = result, cache.iCloudSyncEnabled,
                cache.hasUnpushedCloudChanges
            {
                .pending
            } else {
                .idle
            }
        reportedStatus = (account, nextStatus)
        await reportStatus(account, nextStatus)
    }

    func publishStatus(_ status: ScheduleCloudSyncStatus, for account: CloudAccountContext)
        async
    {
        guard await local.currentAccount() == account, !Task.isCancelled else { return }
        reportedStatus = (account, status)
        await reportStatus(account, status)
    }

    func finishStatus(for account: CloudAccountContext) async {
        guard reportedStatus?.0 == account, reportedStatus?.1 == .syncing else { return }
        if Task.isCancelled {
            await resetCancelledSyncStatusIfNeeded(for: account)
            return
        }
        guard let state = await currentLocalCloudState(matching: account) else {
            if Task.isCancelled {
                await resetCancelledSyncStatusIfNeeded(for: account)
                return
            }
            await publishStatus(.failed("本机日程需要恢复后继续同步。"), for: account)
            return
        }
        await publishStatus(
            state.cache.hasUnpushedCloudChanges ? .pending : .synchronized, for: account)
    }

    func currentLocalCloudState() async -> LocalCloudState? {
        guard !Task.isCancelled else { return nil }
        guard let account = await local.currentAccount(), !account.studentID.isEmpty else {
            pendingCloudConflicts.removeAll()
            promptedConflictSignatures.removeAll()
            return nil
        }
        return await currentLocalCloudState(matching: account)
    }

    func currentLocalCloudState(matching account: CloudAccountContext) async
        -> LocalCloudState?
    {
        guard !Task.isCancelled else { return nil }
        let current = await local.currentAccount()
        for (identifier, conflict) in pendingCloudConflicts where conflict.account != current {
            pendingCloudConflicts[identifier] = nil
            promptedConflictSignatures.remove(conflict.signature)
        }
        guard current == account, !Task.isCancelled else { return nil }
        let result = await local.load(account.session)
        if case .recovered = result { return nil }
        guard let cache = result.cacheIfReadable, cache.iCloudSyncEnabled,
            await local.currentAccount() == account, !Task.isCancelled
        else { return nil }
        return LocalCloudState(cache: cache, account: account)
    }

    func isCurrentCloudState(
        for account: CloudAccountContext,
        expectedUpdatedAt: Date? = nil
    ) async -> Bool {
        guard let state = await currentLocalCloudState(matching: account) else { return false }
        guard let expectedUpdatedAt else { return true }
        return state.cache.updatedAt == expectedUpdatedAt
    }

    func applyRemoteCacheIfCurrent(
        _ cache: ScheduleCache,
        account: CloudAccountContext,
        expectedLocalUpdatedAt: Date
    ) async -> Bool {
        guard let state = await currentLocalCloudState(matching: account),
            state.cache.updatedAt == expectedLocalUpdatedAt
        else { return false }
        var mergedCache = state.cache.applyingCloudSyncState(from: cache)
        guard mergedCache.hasSupportedCourseSections else {
            await publishStatus(
                .failed("iCloud 节次时间表与本机课程存在差异，请重新同步学校课表后重试，或选择保留本机版本。"), for: account)
            return false
        }
        mergedCache.cloudSyncAnchorAt = cache.cloudSyncAnchorAt
        mergedCache.cloudSyncAnchorRecordTag = cache.cloudSyncAnchorRecordTag
        mergedCache.syncData.cloudSyncAnchorUserState = try? ScheduleCloudStateMerge.anchor(
            for: cache)
        mergedCache.hasUnpushedCloudChanges = false
        mergedCache.updatedAt = max(state.cache.updatedAt, cache.updatedAt)
        return await local.save(mergedCache, .cloud, account, expectedLocalUpdatedAt)
    }

    @discardableResult
    func persistCloudSyncState(
        _ serverModifiedAt: Date,
        recordTag: String,
        account: CloudAccountContext,
        anchor: ScheduleCache,
        expectedLocalUpdatedAt: Date
    ) async -> Bool {
        guard !recordTag.isEmpty else {
            await publishStatus(.failed("iCloud 同步版本信息需要重新获取，请重试同步。"), for: account)
            return false
        }
        guard let state = await currentLocalCloudState(matching: account) else { return false }
        var cache = state.cache
        cache.cloudSyncAnchorAt = serverModifiedAt
        cache.cloudSyncAnchorRecordTag = recordTag
        cache.syncData.cloudSyncAnchorUserState = try? ScheduleCloudStateMerge.anchor(
            for: anchor)
        let source: ScheduleCacheSaveSource
        if state.cache.updatedAt == expectedLocalUpdatedAt {
            cache.updatedAt = ScheduleCacheTimestamp.afterCloudSave(
                serverModifiedAt, currentDate: state.cache.updatedAt)
            cache.hasUnpushedCloudChanges = false
            source = .cloud
        } else {
            guard state.cache.hasUnpushedCloudChanges else { return false }
            source = .cloudAnchor
        }
        guard await local.save(cache, source, account, state.cache.updatedAt) else {
            await publishStatus(.failed("日程同步状态保存失败，请重试同步。"), for: account)
            return false
        }
        return true
    }

    func encodeCache(_ cache: ScheduleCache) throws -> String {
        let envelope = ScheduleCloudSyncEnvelope(
            schemaVersion: ScheduleCloudSyncEnvelope.currentSchemaVersion,
            payload: ScheduleCloudSyncEnvelope.Payload(
                updatedAt: cache.updatedAt,
                state: ScheduleCloudSyncState(cache: cache)
            )
        )
        let data = try encoder.encode(envelope)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return json
    }

    func debugDate(_ date: Date) -> String {
        date == .distantPast ? "distantPast" : date.ISO8601Format()
    }

    func logDebug(_ message: String) {
        logger.debug("\(message, privacy: .private)")
    }

    func logError(_ message: String) {
        logger.error("\(message, privacy: .private)")
    }
}
