import Combine
import Foundation
import Observation
import StorageCore

/// 持久化到 `UserDefaults` 的设置快照。
///
/// 设置快照统一承接 UI 层的修改、读写、账号隔离和默认值。
struct AppSettingsSnapshot: Codable, Equatable {
    private let schemaVersion = 1
    /// 机器人隐藏设置同时控制普通帖子过滤与顶部机器人分栏。
    var galleryHideBotPosterInSearch = true
    /// 话廊普通内容中需要隐藏的用户 UID。
    var galleryHiddenUserIDs: [Int] = []
    /// 是否在话廊中过滤匿名内容。
    var galleryHideAnonymousContent = false
    /// 是否使用网页话廊。
    var galleryUseWebView = false
    /// 是否已经看过“导入分享课表”的使用提示。
    var hasSeenSharedScheduleImportGuide = false
    /// 当前账号第一次进入 app 的时间。
    var firstOpenDate: Date?
    /// 当前账号是否已经看过“鸣谢 LINUX DO”提示。
    var hasShownLinuxDoThanksNotice = false

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion
        case galleryHideBotPosterInSearch
        case galleryHiddenUserIDs
        case galleryHideAnonymousContent = "galleryStrictUserFilter"
        case galleryUseWebView
        case hasSeenSharedScheduleImportGuide
        case firstOpenDate
        case hasShownLinuxDoThanksNotice
    }

    init() {}

    static var storageKeys: Set<String> { Set(CodingKeys.allCases.map(\.rawValue)) }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.schemaVersion),
            try container.decode(Int.self, forKey: .schemaVersion) != 1
        {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: container,
                debugDescription: "Unsupported settings format")
        }
        galleryHideBotPosterInSearch =
            try container.decodeIfPresent(Bool.self, forKey: .galleryHideBotPosterInSearch) ?? true
        galleryHiddenUserIDs =
            try container.decodeIfPresent([Int].self, forKey: .galleryHiddenUserIDs) ?? []
        galleryHideAnonymousContent =
            try container.decodeIfPresent(Bool.self, forKey: .galleryHideAnonymousContent) ?? false
        galleryUseWebView =
            try container.decodeIfPresent(Bool.self, forKey: .galleryUseWebView) ?? false
        hasSeenSharedScheduleImportGuide =
            try container.decodeIfPresent(Bool.self, forKey: .hasSeenSharedScheduleImportGuide)
            ?? false
        firstOpenDate = try container.decodeIfPresent(Date.self, forKey: .firstOpenDate)
        hasShownLinuxDoThanksNotice =
            try container.decodeIfPresent(Bool.self, forKey: .hasShownLinuxDoThanksNotice) ?? false
    }
}

/// 同步载荷包含用户偏好字段；首次打开时间和一次性提示状态保留在本机。
nonisolated struct AppSettingsSyncPayload: Codable, Equatable, Sendable {
    var galleryHideBotPosterInSearch: Bool
    var galleryHiddenUserIDs: [Int]
    var galleryHideAnonymousContent: Bool
    var galleryUseWebView: Bool

    enum CodingKeys: String, CodingKey {
        case galleryHideBotPosterInSearch
        case galleryHiddenUserIDs
        case galleryHideAnonymousContent = "galleryStrictUserFilter"
        case galleryUseWebView
    }

    init(snapshot: AppSettingsSnapshot) {
        galleryHideBotPosterInSearch = snapshot.galleryHideBotPosterInSearch
        galleryHiddenUserIDs = snapshot.galleryHiddenUserIDs
        galleryHideAnonymousContent = snapshot.galleryHideAnonymousContent
        galleryUseWebView = snapshot.galleryUseWebView
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        galleryHideBotPosterInSearch =
            try container.decodeIfPresent(Bool.self, forKey: .galleryHideBotPosterInSearch) ?? true
        galleryHiddenUserIDs =
            try container.decodeIfPresent([Int].self, forKey: .galleryHiddenUserIDs) ?? []
        galleryHideAnonymousContent =
            try container.decodeIfPresent(Bool.self, forKey: .galleryHideAnonymousContent) ?? false
        galleryUseWebView =
            try container.decodeIfPresent(Bool.self, forKey: .galleryUseWebView) ?? false
    }
}

@MainActor
/// 应用设置仓库。
///
/// 当前账号的账号偏好和话廊筛选偏好都会统一写入这里，再由具体页面按需读取。
@Observable final class AppSettingsStore {
    private let saveSubject = PassthroughSubject<AppStorageSession, Never>()
    var localSaves: AnyPublisher<AppStorageSession, Never> { saveSubject.eraseToAnyPublisher() }
    private let recoverySubject = PassthroughSubject<AppStorageSession, Never>()
    var recoveries: AnyPublisher<AppStorageSession, Never> { recoverySubject.eraseToAnyPublisher() }
    static let shared = AppSettingsStore()
    /// 各账号设置快照在 `UserDefaults` 中使用的 key 前缀。
    nonisolated static let storageKeyPrefix = "app.settings.snapshot"
    /// 单一共享设置快照的迁移来源 key。
    nonisolated static let legacyStorageKey = "app.settings.snapshot"
    /// 尚未登录时使用的设置分区。
    nonisolated static let defaultAccountIdentifier = "__default__"
    /// 当前安装版本的更新内容版本号；每个版本展示一次。
    nonisolated static let currentStartupNoticeVersion: String = {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }()
    /// 更新内容公告已读状态保存在全局 key，账号切换后继续复用该状态。
    nonisolated static let startupNoticeSeenKey = "app.startup.notice.seen.version"
    /// 历史成绩疑似补考学期筛选按账号保存。
    nonisolated static let courseHistoryHidesMakeupOutliersKey =
        "app.settings.courseHistory.hidesMakeupOutliers"
    /// App Store 自动更新检查使用全局 key，账号切换后继续复用该状态。
    nonisolated static let automaticUpdateChecksEnabledKey =
        "app.settings.automatic-update-checks.enabled"
    /// 机器人帖子隐藏默认值按账号完成一次迁移。
    nonisolated static let galleryBotFilterDefaultMigrationKeyPrefix =
        "app.settings.gallery-hide-bot-default"
    /// 地图与课表时间轴等 `@AppStorage` 视图偏好按账号隔离。
    nonisolated static let scopedViewPreferenceKeys = [
        "map.selectedCampus",
        "map.displayMode",
        "schedule.calendar.axisMode",
    ]
    /// “鸣谢 LINUX DO”提示按账号映射到首周内的延迟天数，分散弹出时间。
    nonisolated static let linuxDoThanksNoticeSpreadDays = 7

    private(set) var snapshot = AppSettingsSnapshot()
    private(set) var hidesCourseHistoryMakeupOutliers = true
    private(set) var automaticUpdateChecksEnabled = true
    private(set) var storageIssue: String?

    private let defaults: UserDefaults
    private let session: () -> AppStorageSession
    private let snapshotStore: AccountScopedCodableStore<AppSettingsSnapshot>
    @ObservationIgnored private var snapshotReadBlocked = false
    @ObservationIgnored private var loadedSession: AppStorageSession?
    /// 初始化当前账号的设置快照。
    init(
        defaults: UserDefaults = AppFileDirectories.defaults,
        session: @escaping () -> AppStorageSession = { AppFileDirectories.currentSession }
    ) {
        self.defaults = defaults
        self.session = session
        snapshotStore = AccountScopedCodableStore(
            keyPrefix: Self.storageKeyPrefix, defaults: defaults, sessionProvider: session,
            guestIdentifier: Self.defaultAccountIdentifier,
            snapshotKeys: AppSettingsSnapshot.storageKeys
        )
        load()
    }

    /// 账号生命周期协调器按顺序重载设置与社区偏好。
    func reloadForCurrentAccount() { load() }

    /// 以下计算属性为视图层提供读取入口；设置方法集中处理 snapshot 写入。
    var galleryHideBotPosterInSearch: Bool { snapshot.galleryHideBotPosterInSearch }
    var galleryHiddenUserIDs: [Int] { snapshot.galleryHiddenUserIDs }
    var galleryHideAnonymousContent: Bool { snapshot.galleryHideAnonymousContent }
    var galleryUseWebView: Bool { snapshot.galleryUseWebView }
    var hasSeenSharedScheduleImportGuide: Bool { snapshot.hasSeenSharedScheduleImportGuide }
    var shouldShowCurrentStartupNotice: Bool {
        defaults.string(forKey: Self.startupNoticeSeenKey) != Self.currentStartupNoticeVersion
    }
    var shouldShowLinuxDoThanksNotice: Bool {
        guard
            let firstOpenDate = snapshot.firstOpenDate,
            !snapshot.hasShownLinuxDoThanksNotice
        else {
            return false
        }

        let dueDate =
            Calendar.current.date(
                byAdding: .day,
                value: Self.thanksNoticeDelayDays(for: currentAccountIdentifier),
                to: firstOpenDate
            ) ?? firstOpenDate
        return Date() >= dueDate
    }

    /// 修改普通帖子页面中的机器人帖子隐藏开关。
    func updateGallerySettings(
        hideBotPosterInSearch: Bool? = nil,
        hiddenUserIDs: [Int]? = nil,
        hideAnonymousContent: Bool? = nil,
        useWebView: Bool? = nil
    ) {
        var updated = snapshot
        if let hideBotPosterInSearch {
            updated.galleryHideBotPosterInSearch = hideBotPosterInSearch
        }
        if let hiddenUserIDs {
            updated.galleryHiddenUserIDs = Self.normalizedHiddenUserIDs(hiddenUserIDs)
        }
        if let hideAnonymousContent {
            updated.galleryHideAnonymousContent = hideAnonymousContent
        }
        if let useWebView {
            updated.galleryUseWebView = useWebView
        }
        save(updated, syncPreferences: true)
    }

    /// 修改历史成绩中的疑似补考学期隐藏开关。
    func setHideMakeupOutliers(_ enabled: Bool) {
        hidesCourseHistoryMakeupOutliers = enabled
        defaults.set(enabled, forKey: currentCourseHistoryHidesMakeupOutliersKey)
    }

    /// 修改启动时的 App Store 自动检查开关。
    func setUpdateChecks(_ enabled: Bool) {
        automaticUpdateChecksEnabled = enabled
        defaults.set(enabled, forKey: Self.automaticUpdateChecksEnabledKey)
    }

    /// 标记当前安装版本的更新内容已经展示。
    func markStartupNoticeSeen() {
        defaults.set(Self.currentStartupNoticeVersion, forKey: Self.startupNoticeSeenKey)
    }

    /// 标记“鸣谢 LINUX DO”提示已经弹出过。
    @discardableResult
    func markThanksNoticeShown(for expectedSession: AppStorageSession) -> Bool {
        guard session() == expectedSession else { return false }
        var updated = snapshot
        updated.hasShownLinuxDoThanksNotice = true
        return save(updated)
    }

    /// 标记“导入分享课表”提示已读。
    func markImportGuideSeen() {
        var updated = snapshot
        updated.hasSeenSharedScheduleImportGuide = true
        save(updated)
    }

    /// 把设置恢复到默认值。
    func resetToDefaults() {
        let current = session()
        for baseKey in Self.scopedViewPreferenceKeys {
            defaults.removeObject(
                forKey: current.key(baseKey, guestIdentifier: Self.defaultAccountIdentifier))
            defaults.removeObject(forKey: baseKey)
        }
        restoreAccountPreferences()
        setHideMakeupOutliers(true)
        setUpdateChecks(true)
    }

    /// 恢复当前账号的设置快照，保留其他业务数据与设备偏好。
    func restoreAccountPreferences() {
        snapshotStore.remove()
        snapshotReadBlocked = false
        snapshot = AppSettingsSnapshot()
        if save() { recoverySubject.send(session()) }
    }

    /// 应用来自 iCloud 的用户偏好，并保留当前设备的一次性提示状态。
    @discardableResult func applySyncedPreferences(_ payload: AppSettingsSyncPayload) -> Bool {
        var updated = snapshot
        updated.galleryHideBotPosterInSearch = payload.galleryHideBotPosterInSearch
        updated.galleryHiddenUserIDs = Self.normalizedHiddenUserIDs(payload.galleryHiddenUserIDs)
        updated.galleryHideAnonymousContent = payload.galleryHideAnonymousContent
        updated.galleryUseWebView = payload.galleryUseWebView
        return save(updated)
    }

    /// 从 `UserDefaults` 加载设置快照。
    ///
    /// 账号切换时重新读取；缺值补齐默认值，损坏值保留源数据并暂停持久化。
    private func load() {
        syncScopedViewPreferences()
        migrateScopedDefaults()
        loadHistoryPreference()
        loadUpdatePreference()
        storageIssue = nil
        let accountID = currentAccountIdentifier
        var stored = snapshotStore.read()
        if case .missing = stored {
            stored = Self.migrateSnapshot(for: accountID, defaults: defaults)
        }
        snapshotReadBlocked = false
        if case .unreadable = stored {
            snapshotReadBlocked = true
            snapshot = AppSettingsSnapshot()
            storageIssue = "账号设置读取失败，原始数据已保留。请先恢复数据，再保存设置。"
            return
        }
        guard let snapshot = stored.value else {
            self.snapshot = AppSettingsSnapshot()
            self.snapshot.firstOpenDate = Date()
            defaults.set(true, forKey: galleryBotFilterDefaultMigrationKey)
            save()
            return
        }
        self.snapshot = snapshot
        let normalizedHiddenUserIDs = Self.normalizedHiddenUserIDs(
            self.snapshot.galleryHiddenUserIDs)
        if self.snapshot.galleryHiddenUserIDs != normalizedHiddenUserIDs {
            self.snapshot.galleryHiddenUserIDs = normalizedHiddenUserIDs
            save(syncPreferences: true)
        }
        if defaults.object(forKey: galleryBotFilterDefaultMigrationKey) == nil {
            self.snapshot.galleryHideBotPosterInSearch = true
            defaults.set(true, forKey: galleryBotFilterDefaultMigrationKey)
            save(syncPreferences: true)
        }
        if self.snapshot.firstOpenDate == nil {
            self.snapshot.firstOpenDate = Date()
            save()
        }
    }

    /// 读取当前账号的历史成绩筛选偏好；首次使用时默认开启并立即持久化。
    private func loadHistoryPreference() {
        let accountKey = currentCourseHistoryHidesMakeupOutliersKey
        if let storedValue = defaults.object(forKey: accountKey) as? Bool {
            hidesCourseHistoryMakeupOutliers = storedValue
        } else if let legacyValue = defaults.object(
            forKey: Self.courseHistoryHidesMakeupOutliersKey) as? Bool
        {
            hidesCourseHistoryMakeupOutliers = legacyValue
            defaults.set(legacyValue, forKey: accountKey)
            defaults.removeObject(forKey: Self.courseHistoryHidesMakeupOutliersKey)
        } else {
            hidesCourseHistoryMakeupOutliers = true
            defaults.set(true, forKey: accountKey)
        }
    }

    /// 读取启动时的 App Store 自动检查开关；首次使用时默认开启并立即持久化。
    private func loadUpdatePreference() {
        if let storedValue = defaults.object(forKey: Self.automaticUpdateChecksEnabledKey) as? Bool
        {
            automaticUpdateChecksEnabled = storedValue
        } else {
            automaticUpdateChecksEnabled = true
            defaults.set(true, forKey: Self.automaticUpdateChecksEnabledKey)
        }
    }

    /// 通过公共账号仓库保存快照，并发布本地保存事件。
    @discardableResult private func save(
        _ updated: AppSettingsSnapshot? = nil, syncPreferences: Bool = false
    ) -> Bool {
        let candidate = updated ?? snapshot
        guard !snapshotReadBlocked, snapshotStore.save(candidate) else {
            storageIssue = "账号设置保存受阻，原始数据已保留。请先恢复数据，再保存设置。"
            return false
        }
        snapshot = candidate
        storageIssue = nil
        if syncPreferences {
            saveSubject.send(session())
        }
        return true
    }

    /// 提供设置快照的静态读取入口。
    static func loadSnapshotFromDefaults() -> AppSettingsSnapshot? {
        loadSnapshotFromDefaults(for: shared.currentAccountIdentifier)
    }

    /// 读取指定账号对应的设置快照。
    static func loadSnapshotFromDefaults(
        for accountID: String, defaults: UserDefaults = AppFileDirectories.defaults
    ) -> AppSettingsSnapshot? {
        let session = AppStorageSession(
            accountIdentifier: accountID == defaultAccountIdentifier ? "" : accountID)
        return AccountScopedCodableStore<AppSettingsSnapshot>(
            keyPrefix: storageKeyPrefix, defaults: defaults, sessionProvider: { session },
            guestIdentifier: defaultAccountIdentifier
        ).load()
    }

    /// 把账号隔离前的快照迁移到当前账号分区。
    private static func migrateSnapshot(for accountID: String, defaults: UserDefaults)
        -> AccountScopedValueRead<AppSettingsSnapshot>
    {
        guard accountID != defaultAccountIdentifier,
            let stored = defaults.object(forKey: legacyStorageKey)
        else { return .missing }
        guard let data = stored as? Data,
            let snapshot = try? JSONDecoder().decode(AppSettingsSnapshot.self, from: data)
        else { return .unreadable }

        defaults.set(data, forKey: storageKey(for: accountID))
        defaults.removeObject(forKey: legacyStorageKey)
        return .value(snapshot)
    }

    private var galleryBotFilterDefaultMigrationKey: String {
        session().key(
            Self.galleryBotFilterDefaultMigrationKeyPrefix,
            guestIdentifier: Self.defaultAccountIdentifier
        )
    }

    private var currentCourseHistoryHidesMakeupOutliersKey: String {
        session().key(
            Self.courseHistoryHidesMakeupOutliersKey,
            guestIdentifier: Self.defaultAccountIdentifier
        )
    }

    /// 按账号生成设置快照的存储 key。
    private static func storageKey(for accountID: String) -> String {
        AppStorageSession(accountIdentifier: accountID).key(
            storageKeyPrefix,
            guestIdentifier: defaultAccountIdentifier
        )
    }

    private func syncScopedViewPreferences() {
        let current = session()
        if let previous = loadedSession, previous != current {
            for baseKey in Self.scopedViewPreferenceKeys {
                let previousKey = previous.key(
                    baseKey, guestIdentifier: Self.defaultAccountIdentifier)
                if let value = defaults.string(forKey: baseKey) {
                    defaults.set(value, forKey: previousKey)
                } else {
                    defaults.removeObject(forKey: previousKey)
                }
            }
        }
        for baseKey in Self.scopedViewPreferenceKeys {
            let currentKey = current.key(baseKey, guestIdentifier: Self.defaultAccountIdentifier)
            if let value = defaults.string(forKey: currentKey) {
                defaults.set(value, forKey: baseKey)
            } else if loadedSession == nil, let legacyValue = defaults.string(forKey: baseKey) {
                defaults.set(legacyValue, forKey: currentKey)
            } else {
                defaults.removeObject(forKey: baseKey)
            }
        }
        loadedSession = current
    }

    private func migrateScopedDefaults() {
        let session = session()
        for prefix in [
            Self.galleryBotFilterDefaultMigrationKeyPrefix,
            Self.courseHistoryHidesMakeupOutliersKey,
        ] {
            let currentKey = session.key(prefix, guestIdentifier: Self.defaultAccountIdentifier)
            let legacyKey = session.legacyKey(
                prefix, guestIdentifier: Self.defaultAccountIdentifier)
            guard currentKey != legacyKey,
                defaults.object(forKey: currentKey) == nil,
                let value = defaults.object(forKey: legacyKey)
            else { continue }
            defaults.set(value, forKey: currentKey)
            defaults.removeObject(forKey: legacyKey)
        }
    }

    private static func normalizedHiddenUserIDs(_ values: [Int]) -> [Int] {
        Array(Set(values.filter { $0 > 0 })).sorted()
    }

    /// 读取当前账号标识；学号为空时使用默认分区。
    private var currentAccountIdentifier: String {
        let session = session()
        return session.isGuest ? Self.defaultAccountIdentifier : session.accountIdentifier
    }

    /// 按账号稳定地映射到首周内的某一天。
    ///
    /// 哈希结果让首次打开当天有机会弹出，并把提示时间分散到 7 天。
    private static func thanksNoticeDelayDays(for accountID: String) -> Int {
        guard linuxDoThanksNoticeSpreadDays > 0 else { return 0 }

        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in accountID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash % UInt64(linuxDoThanksNoticeSpreadDays))
    }
}
