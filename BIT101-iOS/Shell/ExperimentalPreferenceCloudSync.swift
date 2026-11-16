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

/// 用户偏好和成绩缓存的实验性 iCloud 同步域。
nonisolated enum ExperimentalPreferenceSyncDomain: String, CaseIterable, Hashable {
    case appSettings = "app-settings"
    case scoreFilters = "score-filters"
    case scoreCache = "score-cache"
    case galleryMessageRead = "gallery-message-read"
}

nonisolated enum ExperimentalPreferenceSyncDecision: Equatable {
    case applyRemote
    case uploadLocal
    case noChange
}

nonisolated enum ExperimentalPreferenceSyncGuide {
    static func decision(localUpdatedAt: Date?, remoteUpdatedAt: Date?)
        -> ExperimentalPreferenceSyncDecision
    {
        switch (localUpdatedAt, remoteUpdatedAt) {
        case (nil, nil): .noChange
        case (nil, .some): .applyRemote
        case (.some, nil): .uploadLocal
        case (.some(let local), .some(let remote)) where remote > local: .applyRemote
        case (.some(let local), .some(let remote)) where local > remote: .uploadLocal
        default: .noChange
        }
    }
}

nonisolated enum ExperimentalPreferenceCloudQuotaGuide {
    static let maximumValueSize = 1_048_576
    static let maximumValueCount = 1_024
    static let maximumKeyUTF16Count = 128

    static func canStore(
        valueSize: Int,
        existingValueBytes: Int,
        existingKeyCount: Int,
        replacingExistingKey: Bool,
        keyUTF16Count: Int
    ) -> Bool {
        guard keyUTF16Count <= maximumKeyUTF16Count,
            valueSize >= 0,
            valueSize <= maximumValueSize,
            existingValueBytes >= 0,
            existingValueBytes <= maximumValueSize - valueSize
        else { return false }
        return replacingExistingKey || existingKeyCount < maximumValueCount
    }
}

protocol PreferenceCloudStoring: AnyObject {
    var dictionaryRepresentation: [String: Any] { get }
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: PreferenceCloudStoring {}

/// 使用 iCloud Key-Value Store 同步设置、成绩筛选偏好、成绩缓存和消息已读状态。
///
/// 开关保存在当前设备并按学号隔离，默认关闭；设置与筛选按字段合并，已读取并集，成绩按快照版本同步。
@MainActor
@Observable final class ExperimentalPreferenceCloudSync {
    nonisolated enum RecordCleanupScope { case currentAccount, otherAccounts }
    nonisolated enum CloudValue: Equatable, Sendable {
        case missing
        case data(Data)
        case invalid
    }
    nonisolated struct RemoteSnapshot<Payload: Codable & Sendable>: Sendable {
        let envelope: ExperimentalPreferenceSyncEnvelope<Payload>?
        let key: String
        let records: [String: CloudValue]
    }

    static let shared = ExperimentalPreferenceCloudSync(settings: .shared, stores: .shared)

    static var defaultCloudStore: any PreferenceCloudStoring {
        #if DEBUG
        if AppFileDirectories.isRunningIsolatedUnitTest {
            return AutomatedTestPreferenceCloudStore.shared
        }
        #endif
        return NSUbiquitousKeyValueStore.default
    }

    static let logger = Logger(subsystem: "BIT101", category: "PreferenceCloudSync")

    var isEnabled = false
    var syncIssue: String?
    @ObservationIgnored var syncIssueDomain: ExperimentalPreferenceSyncDomain?
    @ObservationIgnored var legacyRecordIssues: [ExperimentalPreferenceSyncDomain: String] =
        [:]

    let defaults: UserDefaults
    let settings: AppSettingsStore
    let stores: AppAccountStores
    let cloudStore: any PreferenceCloudStoring
    let scoreEncryption: ScoreCacheSyncEncryption
    let synchronizedDomains: Set<ExperimentalPreferenceSyncDomain>
    @ObservationIgnored var cloudObserverTask: Task<Void, Never>?
    @ObservationIgnored var reconciliationGeneration = 0
    let cloudAccountGeneration = OSAllocatedUnfairLock(initialState: 0)
    struct Generation: Equatable {
        let reconciliation: Int
        let cloudAccount: Int
    }
    var currentGeneration: Generation {
        Generation(
            reconciliation: reconciliationGeneration,
            cloudAccount: cloudAccountGeneration.withLock { $0 })
    }
    struct PendingScoreMutation {
        var updatedAt: Date
        let remoteSnapshot: Data?
    }
    var pendingScoreMutation: PendingScoreMutation? {
        get {
            guard let record = defaults.dictionary(forKey: pendingScoreKey),
                let date = record["updatedAt"] as? Date
            else { return nil }
            return PendingScoreMutation(
                updatedAt: date, remoteSnapshot: record["remoteSnapshot"] as? Data)
        }
        set {
            guard let newValue else {
                defaults.removeObject(forKey: pendingScoreKey)
                return
            }
            var record: [String: Any] = ["updatedAt": newValue.updatedAt]
            record["remoteSnapshot"] = newValue.remoteSnapshot
            defaults.set(record, forKey: pendingScoreKey)
        }
    }
    var pendingScoreKey: String {
        "experimental.preference-cloud-sync.pending-score.\(localAccountIdentifier)"
    }
    @ObservationIgnored var reconciliationTask: Task<Void, Never>?
    @ObservationIgnored var pendingReconciliationDomains = Set<
        ExperimentalPreferenceSyncDomain
    >()
    @ObservationIgnored var saveSubscriptions = Set<AnyCancellable>()

    init(
        settings: AppSettingsStore,
        stores: AppAccountStores,
        defaults: UserDefaults = AppFileDirectories.defaults,
        cloudStore: any PreferenceCloudStoring = ExperimentalPreferenceCloudSync.defaultCloudStore,
        scoreEncryption: ScoreCacheSyncEncryption? = nil,
        synchronizedDomains: Set<ExperimentalPreferenceSyncDomain> = Set(
            ExperimentalPreferenceSyncDomain.allCases),
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.cloudStore = cloudStore
        self.scoreEncryption = scoreEncryption ?? .production(defaults: defaults)
        self.synchronizedDomains = synchronizedDomains
        self.settings = settings
        self.stores = stores
        isEnabled = loadEnabledPreference()
        capturePreferenceAnchor()
        settings.localSaves.sink { [weak self] in
            self?.localValueDidChange(in: .appSettings, for: $0)
        }.store(in: &saveSubscriptions)
        stores.scoreCache.localSaves.sink { [weak self] in
            self?.localValueDidChange(in: .scoreCache, for: $0)
        }.store(in: &saveSubscriptions)
        stores.scoreFilterPreferences.localSaves.sink { [weak self] in
            self?.localValueDidChange(in: .scoreFilters, for: $0)
        }.store(in: &saveSubscriptions)
        settings.recoveries.sink { [weak self] in
            self?.recoverPreferences(in: .appSettings, for: $0)
        }.store(in: &saveSubscriptions)
        stores.scoreFilterPreferences.recoveries.sink { [weak self] in
            self?.recoverPreferences(in: .scoreFilters, for: $0)
        }.store(in: &saveSubscriptions)
        stores.communityMessages.localSaves.sink { [weak self] in
            self?.localValueDidChange(in: .galleryMessageRead, for: $0)
        }.store(in: &saveSubscriptions)

        let accountChanges = notificationCenter.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification
        )
        .filter { @Sendable [cloudIdentity = ObjectIdentifier(cloudStore)] notification in
            notification.object.map { ObjectIdentifier($0 as AnyObject) } == cloudIdentity
                && (notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? NSNumber)?
                    .intValue == NSUbiquitousKeyValueStoreAccountChange
        }
        accountChanges.merge(with: notificationCenter.publisher(for: .CKAccountChanged))
            .sink { @Sendable [weak self, cloudAccountGeneration] _ in
                cloudAccountGeneration.withLock { $0 &+= 1 }
                Task { @MainActor [weak self] in
                    await Task.yield()
                    self?.reloadForCurrentAccount()
                }
            }.store(in: &saveSubscriptions)

        cloudObserverTask = Task { @MainActor [weak self, cloudStore] in
            for await notification in notificationCenter.notifications(
                named: NSUbiquitousKeyValueStore.didChangeExternallyNotification
            ) {
                guard (notification.object as AnyObject?) === cloudStore else { continue }
                let changedKeys =
                    notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
                let changeReason =
                    (notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? NSNumber)?
                    .intValue
                guard let self else { return }
                self.handleExternalChange(changedKeys: changedKeys, changeReason: changeReason)
            }
        }

    }

    deinit {
        cloudObserverTask?.cancel()
        reconciliationTask?.cancel()
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        defaults.set(enabled, forKey: enabledKey)
        if legacyEnabledKey != enabledKey { defaults.removeObject(forKey: legacyEnabledKey) }
        isEnabled = enabled
        guard enabled else {
            reconciliationGeneration &+= 1
            reconciliationTask?.cancel()
            reconciliationTask = nil
            pendingReconciliationDomains.removeAll()
            syncIssue = nil
            syncIssueDomain = nil
            return
        }

        synchronizeCloudStore()
        scheduleReconciliation(for: ExperimentalPreferenceSyncDomain.allCases)
    }

    /// 本地业务数据发生变化时记录时间；只有实验开关打开才立即上传。
    func localValueDidChange(
        in domain: ExperimentalPreferenceSyncDomain,
        for session: AppStorageSession? = nil
    ) {
        guard synchronizedDomains.contains(domain) else { return }
        let owner = domain == .scoreCache ? stores.scoreSession() : stores.currentSession()
        if let session, session != owner {
            guard domain == .scoreCache || domain == .galleryMessageRead else { return }
            let updatedAt = nextLocalUpdatedAt(for: domain, owner: session)
            setLocalUpdatedAt(updatedAt, for: domain, owner: session)
            if domain == .scoreCache {
                var record: [String: Any] = ["updatedAt": updatedAt]
                record["remoteSnapshot"] = scoreCloudData(owner: session)
                defaults.set(
                    record,
                    forKey:
                        """
                        experimental.preference-cloud-sync.pending-score.\
                        \(session.accountStorageIdentifier)
                        """
                )
            }
            return
        }
        guard localSnapshotIsReadable(domain) else { return }
        switch domain {
        case .appSettings:
            recordPreferences(AppSettingsSyncPayload(snapshot: settings.snapshot), domain: domain)
        case .scoreFilters:
            recordPreferences(
                stores.scoreFilterPreferences.load() ?? ScoreFilterPreferenceSnapshot(),
                domain: domain)
        case .scoreCache:
            let updatedAt = nextLocalUpdatedAt(for: domain)
            pendingScoreMutation = PendingScoreMutation(
                updatedAt: updatedAt, remoteSnapshot: scoreCloudData())
            setLocalUpdatedAt(updatedAt, for: domain)
            if isEnabled { scheduleReconciliation(for: [domain]) }
        case .galleryMessageRead:
            setLocalUpdatedAt(nextLocalUpdatedAt(for: domain), for: domain)
            if isEnabled { scheduleReconciliation(for: [domain]) }
        }
    }

    /// 启动和回到前台时补做一次拉取，兼容系统没有及时投递外部变更通知的情况。
    @discardableResult
    func refreshFromCloudIfNeeded() -> Task<Void, Never>? {
        guard isEnabled else { return nil }
        synchronizeCloudStore()
        scheduleReconciliation(for: ExperimentalPreferenceSyncDomain.allCases)
        return reconciliationTask
    }

    #if DEBUG
    @discardableResult
    func reconcileCloudSnapshot() -> Task<Void, Never>? {
        guard isEnabled else { return nil }
        scheduleReconciliation(for: ExperimentalPreferenceSyncDomain.allCases)
        return reconciliationTask
    }

    func synchronizedVersion(for domain: ExperimentalPreferenceSyncDomain) -> Date? {
        localUpdatedAt(for: domain)
    }
    #endif

    func reloadForCurrentAccount() {
        legacyRecordIssues.removeAll()
        stores.communityMessages.invalidateSnapshot()
        reconciliationGeneration &+= 1
        reconciliationTask?.cancel()
        reconciliationTask = nil
        pendingReconciliationDomains.removeAll()
        syncIssue = nil
        syncIssueDomain = nil
        isEnabled = loadEnabledPreference()
        capturePreferenceAnchor()
        guard isEnabled else { return }
        synchronizeCloudStore()
        scheduleReconciliation(for: ExperimentalPreferenceSyncDomain.allCases)
    }

    /// 用户确认后暂停本机同步，删除所选账号的既有偏好记录。
    @discardableResult
    func removeCloudRecords(in scope: RecordCleanupScope) -> Bool {
        setEnabled(false)
        let owner = accountIdentifier
        let keys = cloudStore.dictionaryRepresentation.keys.filter { key in
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "preference-sync",
                ["v1", "v2"].contains(String(parts[1])),
                !parts[2].isEmpty,
                ExperimentalPreferenceSyncDomain(rawValue: String(parts[3])) != nil
            else { return false }
            return scope == .currentAccount ? parts[2] == owner : parts[2] != owner
        }
        for key in keys { cloudStore.set(nil, forKey: key) }
        guard keys.allSatisfy({ cloudStore.dictionaryRepresentation[$0] == nil }),
            synchronizeCloudStore()
        else {
            syncIssue = "云端偏好记录清理暂时失败。本机同步已暂停，数据继续保留，请稍后重试。"
            syncIssueDomain = nil
            return false
        }
        syncIssue = nil
        syncIssueDomain = nil
        return true
    }

    func handleExternalChange(changedKeys: [String]?, changeReason: Int?) {
        guard isEnabled else { return }
        if changeReason == NSUbiquitousKeyValueStoreAccountChange { return }
        if changeReason == NSUbiquitousKeyValueStoreQuotaViolationChange {
            syncIssue = "BIT101 的 iCloud 同步记录达到应用容量上限。本机设置和成绩缓存继续保留；可在课程表设置中清理云端偏好记录，再开启偏好同步。"
            syncIssueDomain =
                changedKeys?.compactMap { key in
                    ExperimentalPreferenceSyncDomain.allCases.first {
                        cloudKeys(for: $0).contains(key)
                    }
                }.first
            Self.logger.error("iCloud KVS quota violation")
            return
        }
        let domains = ExperimentalPreferenceSyncDomain.allCases.filter {
            changedKeys == nil || cloudKeys(for: $0).contains { changedKeys?.contains($0) == true }
        }
        scheduleReconciliation(for: domains)
    }

    /// KVS 外部变更通知由系统内部串行队列派发；必须等通知栈退出后再读写 KVS，
    /// 否则在同步应用偏好并触发另一域写回时会造成 libdispatch 递归加锁崩溃。
    func scheduleReconciliation(for domains: [ExperimentalPreferenceSyncDomain]) {
        let selected = Set(domains).intersection(synchronizedDomains)
        guard !selected.isEmpty else { return }
        pendingReconciliationDomains.formUnion(selected)
        guard reconciliationTask == nil else { return }

        let generation = currentGeneration
        reconciliationTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.isEnabled else {
                return
            }

            while !Task.isCancelled, self.isEnabled, !self.pendingReconciliationDomains.isEmpty {
                let domains = self.pendingReconciliationDomains
                self.pendingReconciliationDomains.removeAll()

                for domain in ExperimentalPreferenceSyncDomain.allCases
                where domains.contains(domain) {
                    guard !Task.isCancelled, self.isEnabled else { return }
                    await self.reconcile(domain: domain)
                }
            }

            if !Task.isCancelled, self.currentGeneration == generation {
                self.reconciliationTask = nil
            }
        }
    }

    func reconcile(domain: ExperimentalPreferenceSyncDomain) async {
        guard localSnapshotIsReadable(domain) else { return }
        switch domain {
        case .appSettings:
            await reconcilePreferences(
                AppSettingsSyncPayload(snapshot: settings.snapshot), domain: domain,
                apply: settings.applySyncedPreferences)
        case .scoreFilters:
            await reconcilePreferences(
                stores.scoreFilterPreferences.load() ?? ScoreFilterPreferenceSnapshot(),
                domain: domain,
                apply: stores.scoreFilterPreferences.applySynced)
        case .scoreCache:
            let session = stores.scoreSession()
            let version = localUpdatedAt(for: domain)
            do {
                guard let localPayload = try await stores.scoreCache.syncPayload(for: session),
                    !Task.isCancelled, stores.scoreSession() == session,
                    localUpdatedAt(for: domain) == version
                else { return }
                await reconcileScore(localPayload: localPayload, session: session)
            } catch {
                guard stores.scoreSession() == session, localUpdatedAt(for: domain) == version
                else { return }
                reportPreferenceError(error, domain: domain)
            }
        case .galleryMessageRead:
            await reconcileMessages()
        }
    }

    func capturePreferenceAnchor() {
        if synchronizedDomains.contains(.appSettings), localSnapshotIsReadable(.appSettings) {
            captureAnchor(
                AppSettingsSyncPayload(snapshot: settings.snapshot), domain: .appSettings)
        }
        if synchronizedDomains.contains(.scoreFilters), localSnapshotIsReadable(.scoreFilters) {
            captureAnchor(
                stores.scoreFilterPreferences.load() ?? ScoreFilterPreferenceSnapshot(),
                domain: .scoreFilters)
        }
    }

    func localSnapshotIsReadable(_ domain: ExperimentalPreferenceSyncDomain) -> Bool {
        let failed: Bool
        switch domain {
        case .appSettings: failed = settings.storageIssue != nil
        case .scoreFilters: failed = stores.scoreFilterPreferences.hasUnreadableSnapshot
        case .galleryMessageRead: failed = stores.communityMessages.hasUnreadableSnapshot
        case .scoreCache: failed = false
        }
        if failed {
            reportPreferenceError(PreferenceSyncRecordError.invalidStoredValue, domain: domain)
        }
        return !failed
    }

    func captureAnchor<Payload: Codable>(
        _ payload: Payload, domain: ExperimentalPreferenceSyncDomain
    ) {
        do {
            let previous: ExperimentalPreferenceSyncEnvelope<Payload>? =
                try localPreferenceEnvelope(for: domain)
            guard previous == nil else { return }
            let anchor = try PreferenceFieldMerge.recording(
                payload, previous: nil, at: localUpdatedAt(for: domain) ?? .distantPast)
            try storePreferenceEnvelope(anchor, for: domain)
        } catch { reportPreferenceError(error, domain: domain) }
    }
}
