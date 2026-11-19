import Combine
import CommunityTransport
import CommunityUI
import Foundation
import MediaKit
import Observation
import ScheduleDomain
import ScheduleFeature
import ScoreDomain
import ScoreFeature
import ScoreInfrastructure
import StorageCore

/// 应用生命周期持有场景依赖，集中处理账号切换和外部日程展示。
@MainActor
@Observable final class AppAccountLifecycle {
    let scheduleViewModel: ScheduleViewModel
    let scoreViewModel: ScoreViewModel
    let transcriptService: any TrustedTranscriptServicing
    let community: AppCommunityDependencies
    let communityDestinations: AppCommunityDestinations
    let settings: AppSettingsStore
    let localData: AppLocalDataService
    let preferenceCloudSync: ExperimentalPreferenceCloudSync
    let scheduleChanges: AnyPublisher<AppStorageSession, Never>
    let isNotificationPermissionDenied: @MainActor () async -> Bool
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var externalRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var scheduleCloudRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var initialAcademicSyncTask: Task<Void, Never>?
    private let refreshScheduleCloud: @MainActor () async -> Void
    private let prepareSchoolCredentials: @MainActor () async throws -> Void
    private let externalDisplays: any AppExternalDisplayCoordinating
    let prompts: AppPromptCoordinator
    let updates: AppUpdatePromptCoordinator
    private let currentIdentity: () -> CommunitySessionIdentity
    var accountIdentity: CommunitySessionIdentity { currentIdentity() }
    let currentSession: @MainActor () -> AppStorageSession

    func reminderPromptAccount() async -> CommunitySessionIdentity? {
        await Self.reminderPromptAccount(
            currentIdentity: { self.accountIdentity }, isDenied: isNotificationPermissionDenied)
    }

    static func reminderPromptAccount(
        currentIdentity: @MainActor () -> CommunitySessionIdentity,
        isDenied: @MainActor () async -> Bool
    ) async -> CommunitySessionIdentity? {
        let owner = currentIdentity()
        guard await isDenied(), !Task.isCancelled, owner == currentIdentity() else { return nil }
        return owner
    }

    init(
        scheduleViewModel: ScheduleViewModel,
        scoreViewModel: ScoreViewModel? = nil,
        community: AppCommunityDependencies,
        scoreService: any ScoreListServicing,
        transcriptService: any TrustedTranscriptServicing,
        diagnosisSchool: NetworkDiagnosisSchool,
        settings: AppSettingsStore,
        stores: AppAccountStores,
        preferenceCloudSync: ExperimentalPreferenceCloudSync,
        accountChanges: AnyPublisher<CommunitySessionIdentity, Never>,
        currentIdentity: @escaping () -> CommunitySessionIdentity,
        scheduleChanges: AnyPublisher<AppStorageSession, Never>,
        scheduleCloudSync: ScheduleCloudSyncPresentation,
        refreshScheduleCloud: @escaping @MainActor () async -> Void,
        isNotificationPermissionDenied: @escaping @MainActor () async -> Bool,
        loadScheduleCourses:
            @escaping @MainActor (AppStorageSession) async -> [String: [ScoreCourseSummary]],
        media: MediaEnvironment,
        localData: AppLocalDataService,
        externalDisplays: any AppExternalDisplayCoordinating,
        prompts: AppPromptCoordinator = .shared,
        prepareSchoolCredentials: @escaping @MainActor () async throws -> Void = {}
    ) {
        self.scheduleViewModel = scheduleViewModel
        if let scoreViewModel {
            self.scoreViewModel = scoreViewModel
        } else {
            self.scoreViewModel = ScoreViewModel(
                service: scoreService, stores: stores,
                scheduleCoursesChanges: scheduleChanges, loadScheduleCourses: loadScheduleCourses)
        }
        self.community = community
        self.transcriptService = transcriptService
        let updates = AppUpdatePromptCoordinator(settings: settings)
        self.updates = updates
        self.communityDestinations = AppCommunityDestinations(
            dependencies: community, schedule: scheduleViewModel,
            scheduleCloudSync: scheduleCloudSync, media: media, localData: localData,
            school: diagnosisSchool, transcript: transcriptService, updates: updates,
            prompts: prompts)
        self.settings = settings
        self.localData = localData
        self.preferenceCloudSync = preferenceCloudSync
        self.refreshScheduleCloud = refreshScheduleCloud
        self.prepareSchoolCredentials = prepareSchoolCredentials
        self.scheduleChanges = scheduleChanges
        self.isNotificationPermissionDenied = isNotificationPermissionDenied
        self.externalDisplays = externalDisplays
        self.prompts = prompts
        self.currentIdentity = currentIdentity
        self.currentSession = stores.currentSession
        accountChanges
            .sink { [weak self] identity in
                guard identity == currentIdentity() else { return }
                self?.accountDidChange()
            }
            .store(in: &subscriptions)
        scheduleChanges
            .sink { [weak self] session in
                guard let self, session == self.currentSession() else { return }
                self.refreshExternalDisplays(
                    trigger: "schedule_cache_changed", syncWidgetSnapshot: true)
            }
            .store(in: &subscriptions)
    }

    deinit {
        externalRefreshTask?.cancel()
        scheduleCloudRefreshTask?.cancel()
        initialAcademicSyncTask?.cancel()
    }

    func invalidate() {
        localData.invalidate()
        subscriptions.removeAll()
        externalRefreshTask?.cancel()
        externalRefreshTask = nil
        scheduleCloudRefreshTask?.cancel()
        scheduleCloudRefreshTask = nil
        initialAcademicSyncTask?.cancel()
        initialAcademicSyncTask = nil
        communityDestinations.settingsDependencies.account.profileMutation.cancel()
        community.resetForCurrentAccount()
        scheduleViewModel.resetForCurrentAccount()
        scoreViewModel.resetForCurrentAccount()
        prompts.invalidate()
    }

    func start() {
        #if DEBUG
        guard
            AppUITestBootstrap.usesProductionComposition || !AppFileDirectories.isRunningUITest
        else { return }
        #endif
        externalDisplays.activate()
        preferenceCloudSync.refreshFromCloudIfNeeded()
        refreshScheduleFromCloud()
        refreshExternalDisplays(trigger: "app_launch_task", syncWidgetSnapshot: true)
    }

    func accountDidChange() {
        externalRefreshTask?.cancel()
        initialAcademicSyncTask?.cancel()
        initialAcademicSyncTask = nil
        prompts.accountDidChange(to: currentIdentity())
        externalDisplays.resetAccountPresentation()
        settings.reloadForCurrentAccount()
        preferenceCloudSync.reloadForCurrentAccount()
        communityDestinations.settingsDependencies.account.profileMutation.cancel()
        community.resetForCurrentAccount()
        scheduleViewModel.resetForCurrentAccount()
        scoreViewModel.resetForCurrentAccount()
        refreshScheduleFromCloud()
        refreshExternalDisplays(trigger: "login_storage_changed", syncWidgetSnapshot: true)
    }

    func sceneBecameActive() {
        preferenceCloudSync.refreshFromCloudIfNeeded()
        refreshScheduleFromCloud()
        refreshExternalDisplays(trigger: "scene_active", syncWidgetSnapshot: true)
    }

    private func refreshScheduleFromCloud() {
        #if DEBUG
        guard
            AppUITestBootstrap.usesProductionComposition || !AppFileDirectories.isRunningUITest
        else { return }
        #endif
        scheduleCloudRefreshTask?.cancel()
        let session = currentSession()
        let identity = currentIdentity()
        scheduleCloudRefreshTask = Task { [refreshScheduleCloud, currentSession, currentIdentity] in
            guard !Task.isCancelled, session == currentSession(), identity == currentIdentity()
            else { return }
            await refreshScheduleCloud()
        }
    }

    private func refreshExternalDisplays(trigger: String, syncWidgetSnapshot: Bool) {
        #if DEBUG
        guard
            AppUITestBootstrap.usesProductionComposition || !AppFileDirectories.isRunningUITest
        else { return }
        #endif
        externalRefreshTask?.cancel()
        let session = currentSession()
        externalRefreshTask = Task { [externalDisplays] in
            await externalDisplays.refresh(
                trigger: trigger, syncWidgetSnapshot: syncWidgetSnapshot, session: session)
        }
    }

    private enum VerificationOwner {
        case nativeSSO, course, ddl, score
    }

    private var hasPendingInitialAcademicSync: Bool {
        scheduleViewModel.needsAutomaticCourseSync
            || scheduleViewModel.ddl.needsAutomaticDDLSync
            || scheduleViewModel.classroom.needsAutomaticClassroomSync
            || scoreViewModel.needsInitialScoreSync
    }

    private var activeVerificationOwner: VerificationOwner? {
        if SchoolSMSPrompt.shared.isPresenting { return .nativeSSO }
        if scheduleViewModel.verificationChallenge != nil
            || scheduleViewModel.isSubmittingVerificationCode
        {
            return .course
        }
        if scheduleViewModel.ddl.hasPendingVerification { return .ddl }
        if scoreViewModel.hasPendingVerification { return .score }
        return nil
    }

    func syncInitialAcademicDataIfNeeded() async {
        #if DEBUG
        guard
            AppUITestBootstrap.usesProductionComposition || !AppFileDirectories.isRunningUITest
        else { return }
        #endif
        if let existing = initialAcademicSyncTask {
            await existing.value
            return
        }
        let owner = accountIdentity
        let task = Task { @MainActor [weak self] in
            defer { self?.initialAcademicSyncTask = nil }
            await self?.performInitialAcademicSync(owner: owner)
        }
        initialAcademicSyncTask = task
        await task.value
    }

    private func performInitialAcademicSync(owner: CommunitySessionIdentity) async {
        await scheduleViewModel.loadIfNeeded()
        await scoreViewModel.restoreCachedDataIfNeeded()
        guard !Task.isCancelled, owner == accountIdentity, hasPendingInitialAcademicSync else {
            return
        }
        do {
            try await prepareSchoolCredentials()
        } catch {
            return
        }
        guard !Task.isCancelled, owner == accountIdentity else { return }
        await runCoordinatedAcademicSync(owner: owner, allowRetryAfterVerification: true)
    }

    private func runCoordinatedAcademicSync(
        owner: CommunitySessionIdentity,
        allowRetryAfterVerification: Bool
    ) async {
        let initialSMS = SchoolSMSPrompt.shared.completedVerificationCount
        let initialCourse = scheduleViewModel.completedVerificationCount
        let initialDDL = scheduleViewModel.ddl.completedVerificationCount
        let initialScore = scoreViewModel.completedVerificationCount
        let runCourse = scheduleViewModel.needsAutomaticCourseSync
        let runDDL = scheduleViewModel.ddl.needsAutomaticDDLSync
        let runClassroom = scheduleViewModel.classroom.needsAutomaticClassroomSync
        let runScore = scoreViewModel.needsInitialScoreSync
        guard runCourse || runDDL || runClassroom || runScore else { return }

        var finished = false
        let batch = Task { @MainActor [scheduleViewModel, scoreViewModel] in
            async let courses: Void =
                runCourse ? scheduleViewModel.syncInitialCoursesIfNeeded() : ()
            async let ddl: Void =
                runDDL ? scheduleViewModel.ddl.syncInitialDDLIfNeeded() : ()
            async let classrooms: Void =
                runClassroom ? scheduleViewModel.classroom.syncInitialClassroomsIfNeeded() : ()
            async let scores: Void =
                runScore ? scoreViewModel.syncInitialScoresIfNeeded() : ()
            _ = await (courses, ddl, classrooms, scores)
            finished = true
        }

        var intercepted: VerificationOwner?
        while !finished, !Task.isCancelled, owner == accountIdentity {
            if let current = activeVerificationOwner {
                intercepted = current
                suspendPeers(keeping: current)
                break
            }
            await waitForObservationChange { [weak self] in
                _ = self?.activeVerificationOwner
            }
        }

        if let intercepted {
            while !Task.isCancelled, owner == accountIdentity,
                activeVerificationOwner == intercepted
            {
                await waitForObservationChange { [weak self] in
                    _ = self?.activeVerificationOwner
                }
            }
        }

        await batch.value
        guard let intercepted, allowRetryAfterVerification, !Task.isCancelled,
            owner == accountIdentity
        else { return }

        let verified: Bool
        switch intercepted {
        case .nativeSSO: verified = SchoolSMSPrompt.shared.completedVerificationCount > initialSMS
        case .course: verified = scheduleViewModel.completedVerificationCount > initialCourse
        case .ddl: verified = scheduleViewModel.ddl.completedVerificationCount > initialDDL
        case .score: verified = scoreViewModel.completedVerificationCount > initialScore
        }
        guard verified, hasPendingInitialAcademicSync else { return }
        await runCoordinatedAcademicSync(owner: owner, allowRetryAfterVerification: false)
    }

    private func suspendPeers(keeping active: VerificationOwner) {
        switch active {
        case .nativeSSO:
            scheduleViewModel.ddl.suspendDDLSyncForAuth()
        case .course:
            scheduleViewModel.ddl.suspendDDLSyncForAuth()
            scheduleViewModel.classroom.suspendClassroomSyncForAuth()
            scoreViewModel.suspendScoreSyncForAuth()
        case .ddl:
            scheduleViewModel.suspendCourseSyncForAuth()
            scheduleViewModel.classroom.suspendClassroomSyncForAuth()
            scoreViewModel.suspendScoreSyncForAuth()
        case .score:
            scheduleViewModel.suspendCourseSyncForAuth()
            scheduleViewModel.ddl.suspendDDLSyncForAuth()
            scheduleViewModel.classroom.suspendClassroomSyncForAuth()
        }
    }

    private func waitForObservationChange(_ observe: @escaping @MainActor () -> Void) async {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        withObservationTracking {
            observe()
        } onChange: {
            continuation.yield(())
            continuation.finish()
        }
        let fallback = Task {
            try? await Task.sleep(for: .milliseconds(250))
            continuation.yield(())
            continuation.finish()
        }
        defer { fallback.cancel() }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}
