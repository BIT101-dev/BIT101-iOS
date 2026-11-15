import CommunityTransport
import Foundation
import StorageCore
import SwiftUI
import TransportCore

nonisolated enum BIT101AppStore {
    nonisolated static let url = AppURL.required(
        "https://apps.apple.com/cn/app/bit101/id6761147125")

    static func acceptsUpdateURL(_ url: URL) -> Bool {
        AppURL.isSameOrigin(url, as: Self.url)
            && url.pathComponents.contains("id6761147125")
    }
}

/// App Store Lookup API 中与更新提醒有关的最小数据集。
nonisolated struct AppStoreRelease: Codable, Equatable, Identifiable, Sendable {
    let version: String
    let releaseNotes: String?
    let currentVersionReleaseDate: Date?
    let trackViewURL: URL?

    init(
        version: String, releaseNotes: String?, currentVersionReleaseDate: Date? = nil,
        trackViewURL: URL?
    ) {
        self.version = version
        self.releaseNotes = releaseNotes
        self.currentVersionReleaseDate = currentVersionReleaseDate
        self.trackViewURL = trackViewURL
    }

    var id: String { version }

    var updateMessage: String {
        let notes = releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return notes.isEmpty ? "新版本已发布，建议前往 App Store 更新。" : notes
    }

    var appStoreURL: URL {
        if let trackViewURL,
            BIT101AppStore.acceptsUpdateURL(trackViewURL)
        {
            return trackViewURL
        }
        return BIT101AppStore.url
    }
}

enum AppStoreUpdateCheckResult: Equatable {
    case update(AppStoreRelease)
    case current
}

nonisolated enum AppStoreLookup {
    static func makeRequest(now: Date = Date()) throws -> URLRequest {
        let url = AppURL.required("https://itunes.apple.com/lookup?id=6761147125&country=cn")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        components?.queryItems =
            queryItems + [
                URLQueryItem(name: "requestTime", value: String(Int(now.timeIntervalSince1970)))
            ]
        guard let lookupURL = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(
            url: lookupURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private struct Response: Decodable {
        struct Result: Decodable {
            let version: String
            let releaseNotes: String?
            let currentVersionReleaseDate: String
            let bundleId: String
            let trackViewUrl: URL
        }
        let resultCount: Int
        let results: [Result]
    }

    static func parse(_ data: Data) throws -> (release: AppStoreRelease, count: Int) {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.resultCount > 0, response.resultCount == response.results.count,
            let result = response.results.first,
            !result.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            result.bundleId == "BIT101-dev.BIT101-iOS",
            BIT101AppStore.acceptsUpdateURL(result.trackViewUrl),
            let date = ISO8601DateFormatter().date(from: result.currentVersionReleaseDate)
        else { throw URLError(.cannotParseResponse) }
        return (
            AppStoreRelease(
                version: result.version, releaseNotes: result.releaseNotes,
                currentVersionReleaseDate: date, trackViewURL: result.trackViewUrl),
            response.resultCount
        )
    }
}

enum AppVersionComparison {
    /// App Store 公开版本号按数字段比较，`1.10` 按数值顺序位于 `1.9` 之后。
    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        candidate.compare(installed, options: .numeric) == .orderedDescending
    }
}

/// App Store 更新检查器保存查询结果、忽略版本和展示冷却状态，并按 24 小时节流查询。
@MainActor
final class AppUpdateChecker {
    typealias DataLoader = (URLRequest) async throws -> (Data, URLResponse)

    nonisolated static let queryInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let minimumReleaseAge: TimeInterval = 7 * 24 * 60 * 60
    nonisolated static let lastAttemptKey = "app.update-check.last-attempt"
    nonisolated static let cachedReleaseKey = "app.update-check.cached-release"
    nonisolated static let ignoredVersionKey = "app.update-check.ignored-version"
    nonisolated static let lastPresentedAtKey = "app.update-check.last-presented-at"
    nonisolated static let lastPresentedVersionKey = "app.update-check.last-presented-version"

    private let defaults: UserDefaults
    private let now: () -> Date
    private let installedVersion: () -> String
    private let loadData: DataLoader
    private var lookupRevision = 0
    private var acceptedLookupRevision = 0

    init(
        defaults: UserDefaults = AppFileDirectories.defaults,
        now: @escaping () -> Date = Date.init,
        installedVersion: @escaping () -> String = {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        },
        loadData: @escaping DataLoader = { request in
            let response = try await HTTPClient.shared.send(request, accepting: 100..<600)
            return (response.data, response.response)
        }
    ) {
        self.defaults = defaults
        self.now = now
        self.installedVersion = installedVersion
        self.loadData = loadData

        #if DEBUG
        // 真机更新提醒 smoke 使用；显式传入启动环境变量时清除提醒冷却；Release 构建使用常规检查流程。
        if ProcessInfo.processInfo.environment["BIT101_UPDATE_PROMPT_SMOKE_RESET"] == "1" {
            [
                Self.lastAttemptKey,
                Self.cachedReleaseKey,
                Self.ignoredVersionKey,
                Self.lastPresentedAtKey,
                Self.lastPresentedVersionKey,
            ].forEach(defaults.removeObject(forKey:))
        }
        #endif
    }

    /// 每次冷启动调用一次。联网查询与弹窗展示分别按 24 小时冷却控制。
    func releaseToPresentAtLaunch() async -> AppStoreRelease? {
        let currentDate = now()
        if let lastAttempt = defaults.object(forKey: Self.lastAttemptKey) as? Date {
            let elapsed = currentDate.timeIntervalSince(lastAttempt)
            if elapsed >= 0, elapsed < Self.queryInterval {
                return eligibleRelease(from: cachedRelease())
            }
        }

        // 查询发起时立即记录时间，成功和失败结果都计入 24 小时查询冷却。
        defaults.set(currentDate, forKey: Self.lastAttemptKey)

        do {
            let release = try await fetchLatestRelease()
            cache(release)
            return eligibleRelease(from: release)
        } catch {
            // 查询失败时启动流程继续；存在可信缓存时，流程继续使用缓存完成本地判断。
            return eligibleRelease(from: cachedRelease())
        }
    }

    /// 手动检查跳过自动检查的时间冷却和展示限制，使用同一条 App Store 查询链路。
    func checkManually() async throws -> AppStoreUpdateCheckResult {
        defaults.set(now(), forKey: Self.lastAttemptKey)
        let release = try await fetchLatestRelease()
        cache(release)

        guard AppVersionComparison.isNewer(release.version, than: installedVersion()) else {
            return .current
        }
        return .update(release)
    }

    func ignore(version: String) {
        defaults.set(version, forKey: Self.ignoredVersionKey)
    }

    /// 弹窗安排展示时立即记录时间和版本；各操作共用 24 小时展示冷却。
    func markPresented(version: String) {
        defaults.set(now(), forKey: Self.lastPresentedAtKey)
        defaults.set(version, forKey: Self.lastPresentedVersionKey)
    }

    private func fetchLatestRelease() async throws -> AppStoreRelease {
        lookupRevision += 1
        let revision = lookupRevision
        let request = try AppStoreLookup.makeRequest(now: now())
        let (data, response) = try await loadData(request)
        guard let httpResponse = response as? HTTPURLResponse,
            (200..<300).contains(httpResponse.statusCode),
            AppURL.isSameOrigin(httpResponse.url, as: request.url)
        else {
            throw URLError(.badServerResponse)
        }

        let release = try AppStoreLookup.parse(data).release
        guard revision >= acceptedLookupRevision else { throw CancellationError() }
        acceptedLookupRevision = revision
        return release
    }

    private func cachedRelease() -> AppStoreRelease? {
        guard let data = defaults.data(forKey: Self.cachedReleaseKey) else { return nil }
        return try? JSONDecoder().decode(AppStoreRelease.self, from: data)
    }

    private func cache(_ release: AppStoreRelease) {
        if let encoded = try? JSONEncoder().encode(release) {
            defaults.set(encoded, forKey: Self.cachedReleaseKey)
        }
    }

    private func eligibleRelease(from release: AppStoreRelease?) -> AppStoreRelease? {
        guard let release,
            isOldEnoughToPresent(release),
            AppVersionComparison.isNewer(release.version, than: installedVersion()),
            defaults.string(forKey: Self.ignoredVersionKey) != release.version,
            !wasRecentlyPresented(version: release.version)
        else {
            return nil
        }
        return release
    }

    private func isOldEnoughToPresent(_ release: AppStoreRelease) -> Bool {
        guard let currentVersionReleaseDate = release.currentVersionReleaseDate else {
            return false
        }
        return now().timeIntervalSince(currentVersionReleaseDate) >= Self.minimumReleaseAge
    }

    private func wasRecentlyPresented(version: String) -> Bool {
        guard defaults.string(forKey: Self.lastPresentedVersionKey) == version,
            let presentedAt = defaults.object(forKey: Self.lastPresentedAtKey) as? Date
        else {
            return false
        }

        let elapsed = now().timeIntervalSince(presentedAt)
        return elapsed >= 0 && elapsed < Self.queryInterval
    }
}

/// 单个原生弹窗里的一个操作。
struct AppPromptAction: Identifiable {
    let id: String
    let title: String
    let role: ButtonRole?
    let isDefault: Bool
    let handler: @MainActor () -> Void

    init(
        id: String,
        title: String,
        role: ButtonRole? = nil,
        isDefault: Bool = false,
        handler: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.role = role
        self.isDefault = isDefault
        self.handler = handler
    }
}

/// 应用级原生弹窗请求。启动弹窗统一由同一个协调器展示。
struct AppPrompt: Identifiable {
    let id: String
    let account: CommunitySessionIdentity?
    let title: String
    let message: String
    let actions: [AppPromptAction]
    let onPresent: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void
    let onCancel: @MainActor () -> Void

    init(
        id: String,
        title: String,
        message: String,
        actions: [AppPromptAction],
        account: CommunitySessionIdentity? = nil,
        onPresent: @escaping @MainActor () -> Void = {},
        onDismiss: @escaping @MainActor () -> Void = {},
        onCancel: @escaping @MainActor () -> Void = {}
    ) {
        self.id =
            account.map {
                """
                \(id)-\(AccountStorageIdentity.stableToken(for: $0.accountIdentifier))-\
                \($0.generation)
                """
            } ?? id
        self.account = account
        self.title = title
        self.message = message
        self.actions = actions
        self.onPresent = onPresent
        self.onDismiss = onDismiss
        self.onCancel = onCancel
    }
}

/// 应用级弹窗队列。SwiftUI 在同一时刻展示一个 `.alert`。
@MainActor
@Observable final class AppPromptCoordinator {
    private struct DismissalWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    static let shared = AppPromptCoordinator()

    private(set) var activePrompt: AppPrompt?

    @ObservationIgnored private var queue: [AppPrompt] = []
    @ObservationIgnored private var queuedIDs: Set<String> = []
    @ObservationIgnored private var handledIDs: Set<String> = []
    @ObservationIgnored private var advanceTask: Task<Void, Never>?
    private let advanceDelay: Duration
    @ObservationIgnored private var dismissalWaiters: [String: [DismissalWaiter]] = [:]
    @ObservationIgnored private(set) var isHostReady = false

    init(advanceDelay: Duration = .milliseconds(350)) {
        self.advanceDelay = advanceDelay
    }

    func markHostReady() {
        isHostReady = true
    }

    func enqueue(_ prompt: AppPrompt) {
        guard activePrompt?.id != prompt.id,
            !queuedIDs.contains(prompt.id),
            !handledIDs.contains(prompt.id)
        else { return }

        queuedIDs.insert(prompt.id)
        queue.append(prompt)
        presentNextIfPossible()
    }

    func enqueueAndWait(_ prompt: AppPrompt) async {
        guard isHostReady else {
            enqueue(prompt)
            return
        }
        guard !handledIDs.contains(prompt.id) else { return }
        let promptID = prompt.id
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                dismissalWaiters[prompt.id, default: []].append(
                    DismissalWaiter(id: waiterID, continuation: continuation)
                )
                enqueue(prompt)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelWaiter(promptID: promptID, waiterID: waiterID)
            }
        }
    }

    private func cancelWaiter(promptID: String, waiterID: UUID) {
        guard var waiters = dismissalWaiters[promptID],
            let index = waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            dismissalWaiters[promptID] = nil
        } else {
            dismissalWaiters[promptID] = waiters
        }
        waiter.continuation.resume()
    }

    func perform(_ action: AppPromptAction, promptID: String?) {
        guard let promptID, activePrompt?.id == promptID else { return }
        action.handler()
        finishActivePrompt()
    }

    func accountDidChange(to identity: CommunitySessionIdentity) {
        let canceled = queue.filter { $0.account != nil && $0.account != identity }
        queue.removeAll { $0.account != nil && $0.account != identity }
        for prompt in canceled {
            queuedIDs.remove(prompt.id)
            prompt.onCancel()
            resumeWaiters(for: prompt.id)
        }
        if let account = activePrompt?.account, account != identity {
            finishActivePrompt(canceled: true)
        }
    }

    func invalidate() {
        advanceTask?.cancel()
        advanceTask = nil
        let pending = queue
        queue.removeAll()
        queuedIDs.removeAll()
        for prompt in pending {
            prompt.onCancel()
            resumeWaiters(for: prompt.id)
        }
        if let activePrompt {
            activePrompt.onCancel()
            self.activePrompt = nil
            resumeWaiters(for: activePrompt.id)
        }
    }

    /// 系统手势或其它系统级关闭路径同样必须推进队列。
    func alertPresentationChanged(isPresented: Bool, promptID: String?) {
        if !isPresented, let promptID, activePrompt?.id == promptID {
            finishActivePrompt()
        }
    }

    private func finishActivePrompt(canceled: Bool = false) {
        guard let activePrompt else { return }
        if canceled {
            activePrompt.onCancel()
        } else {
            activePrompt.onDismiss()
            handledIDs.insert(activePrompt.id)
        }
        self.activePrompt = nil
        resumeWaiters(for: activePrompt.id)

        // 测试或动画已关闭的宿主显式关闭退场等待时，队列立即推进；队列行为直接由当前调用决定。
        if advanceDelay == .zero {
            presentNextIfPossible()
            return
        }

        // 等待系统完成上一条 alert 的退场动画，再交付下一项。
        advanceTask?.cancel()
        let delay = advanceDelay
        advanceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.advanceTask = nil
            self.presentNextIfPossible()
        }
    }

    private func presentNextIfPossible() {
        guard activePrompt == nil, advanceTask == nil, !queue.isEmpty else { return }
        let prompt = queue.removeFirst()
        queuedIDs.remove(prompt.id)
        activePrompt = prompt
        // 这一项成为唯一活动弹窗后，组件记录展示状态。
        prompt.onPresent()
    }

    private func resumeWaiters(for promptID: String) {
        let waiters = dismissalWaiters.removeValue(forKey: promptID) ?? []
        waiters.forEach { $0.continuation.resume() }
    }
}

/// App 根节点统一管理更新查询状态，登录页和登录后壳层共用同一条查询流程。
@MainActor
final class AppUpdatePromptCoordinator {
    private let settings: AppSettingsStore
    private let checker: AppUpdateChecker
    private let emergencyChecker: EmergencyUpdateChecker
    private var didCheckThisLaunch = false

    init(
        settings: AppSettingsStore,
        checker: AppUpdateChecker? = nil,
        emergencyChecker: EmergencyUpdateChecker? = nil
    ) {
        self.settings = settings
        self.checker = checker ?? AppUpdateChecker()
        self.emergencyChecker = emergencyChecker ?? EmergencyUpdateChecker()
    }

    enum LaunchNotice {
        case emergency(EmergencyUpdateNotice)
        case appStore(AppStoreRelease)
    }

    /// 两项检查并行启动；紧急检查产生通知时交付紧急弹窗，其他结果交付 App Store 弹窗。
    func noticeToPresentAtLaunch() async -> LaunchNotice? {
        guard !didCheckThisLaunch else { return nil }
        didCheckThisLaunch = true

        let storeTask: Task<AppStoreRelease?, Never>?
        if settings.automaticUpdateChecksEnabled {
            storeTask = Task { await checker.releaseToPresentAtLaunch() }
        } else {
            storeTask = nil
        }
        if let emergency = await emergencyChecker.noticeToPresentAtLaunch() {
            storeTask?.cancel()
            return .emergency(emergency)
        }
        if let storeTask {
            return await storeTask.value.map(LaunchNotice.appStore)
        }
        return nil
    }

    func checkManually() async throws -> AppStoreUpdateCheckResult {
        try await checker.checkManually()
    }

    func markPresented(version: String) {
        checker.markPresented(version: version)
    }

    func ignore(version: String) {
        checker.ignore(version: version)
    }

    func ignoreEmergencyForToday(noticeID: String) {
        emergencyChecker.ignoreForToday(noticeID: noticeID)
    }
}

private struct AppPromptHostModifier: ViewModifier {
    @Environment(\.openURL) private var openURL
    var promptCoordinator: AppPromptCoordinator
    let updateCoordinator: AppUpdatePromptCoordinator

    init(
        promptCoordinator: AppPromptCoordinator,
        updateCoordinator: AppUpdatePromptCoordinator
    ) {
        self.promptCoordinator = promptCoordinator
        self.updateCoordinator = updateCoordinator
        promptCoordinator.markHostReady()
        _ = NetworkConnectionDescription.shared
    }

    func body(content: Content) -> some View {
        let presentedPromptID = promptCoordinator.activePrompt?.id
        content
            .task {
                guard let notice = await updateCoordinator.noticeToPresentAtLaunch() else { return }
                switch notice {
                case .emergency(let emergency):
                    promptCoordinator.enqueue(
                        AppPrompt(
                            id: "emergency-update-\(emergency.noticeID)",
                            title: emergency.title,
                            message: emergency.message,
                            actions: [
                                AppPromptAction(
                                    id: "open-store",
                                    title: "立即更新",
                                    isDefault: true
                                ) {
                                    openURL(emergency.safeUpdateURL)
                                },
                                AppPromptAction(id: "ignore-today", title: "今日忽略") {
                                    updateCoordinator.ignoreEmergencyForToday(
                                        noticeID: emergency.noticeID)
                                },
                            ]
                        ))
                case .appStore(let release):
                    promptCoordinator.enqueue(
                        AppPrompt(
                            id: "app-update-\(release.version)",
                            title: "发现新版本 \(release.version)",
                            message: release.updateMessage,
                            actions: [
                                AppPromptAction(
                                    id: "open-store",
                                    title: "前往 App Store",
                                    isDefault: true
                                ) {
                                    openURL(release.appStoreURL)
                                },
                                AppPromptAction(id: "dismiss", title: "本次忽略") {},
                                AppPromptAction(id: "ignore-version", title: "忽略此版本") {
                                    updateCoordinator.ignore(version: release.version)
                                },
                            ],
                            onPresent: {
                                updateCoordinator.markPresented(version: release.version)
                            }
                        ))
                }
            }
            .alert(
                promptCoordinator.activePrompt?.title ?? "",
                isPresented: Binding(
                    get: { promptCoordinator.activePrompt != nil },
                    set: {
                        promptCoordinator.alertPresentationChanged(
                            isPresented: $0, promptID: presentedPromptID)
                    }
                ),
                presenting: promptCoordinator.activePrompt
            ) {
                prompt in
                ForEach(prompt.actions) { action in
                    if action.isDefault {
                        Button(action.title, role: action.role) {
                            promptCoordinator.perform(action, promptID: prompt.id)
                        }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("ui.app-prompt-host-modifier.default-action")
                    } else {
                        Button(action.title, role: action.role) {
                            promptCoordinator.perform(action, promptID: prompt.id)
                        }
                        .accessibilityIdentifier("ui.app-prompt-host-modifier.action")
                    }
                }
            } message: { prompt in
                Text(prompt.message)
            }
    }
}

extension View {
    func appPromptHost(updates: AppUpdatePromptCoordinator, prompts: AppPromptCoordinator)
        -> some View
    {
        modifier(AppPromptHostModifier(promptCoordinator: prompts, updateCoordinator: updates))
    }
}
