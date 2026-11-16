import ClientCore
import Combine
import CommunityCore
import CommunityPersistence
import CommunityTransport
import DesignSystemKit
import Foundation
import ScheduleDomain
import ScoreDomain
import StorageCore
import Testing
import TransportCore
import os

@testable import BIT101_iOS
@testable import CommunityUI
@testable import GalleryFeature
@testable import MediaKit
@testable import ScheduleFeature
@testable import ScheduleInfrastructure
@testable import ScoreInfrastructure

@MainActor
final class LogoutServiceStub: LoginServicing {
    var savedStudentID = "1120250001"
    var hasCachedSession = true
    let subject = PassthroughSubject<Void, Never>()
    var sessionChanges: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    func checkLogin() async throws -> String? { hasCachedSession ? savedStudentID : nil }
    func login(studentID: String, password: String) async throws -> String {
        savedStudentID = studentID
        hasCachedSession = true
        return studentID
    }
    func logout() { hasCachedSession = false }
}

@MainActor
final class PreferenceMemoryScoreKeys: LoginCredentialsStoring {
    var values: [String: String] = [:]
    var allowsDeletion = true
    func read(account: String) throws -> String { values[account] ?? "" }
    func save(_ value: String, account: String) throws { values[account] = value }
    func delete(account: String) -> Bool {
        guard allowsDeletion else { return false }
        values[account] = nil
        return true
    }
}

@MainActor
@Suite("Experimental preference iCloud sync", .serialized)
struct ExperimentalPreferenceCloudSyncTests {
    let preferenceDomain = "BIT101Tests.preference-sync"

    final class Account {
        var session = AppStorageSession(accountIdentifier: "preference-account") {
            didSet {
                generation &+= 1
                changes.send(identity)
            }
        }
        private var generation = 0
        let changes = PassthroughSubject<CommunitySessionIdentity, Never>()
        var identity: CommunitySessionIdentity {
            .init(accountIdentifier: session.accountIdentifier, generation: generation)
        }
    }

    final class MemoryCloud: PreferenceCloudStoring {
        var values: [String: Any] = [:]
        var dictionaryRepresentation: [String: Any] {
            get {
                beforeSnapshotRead?()
                return values
            }
            set { values = newValue }
        }
        let scoreKeys = PreferenceMemoryScoreKeys()
        var synchronizationSucceeds = true
        var synchronizationCalls = 0
        var onSet: ((String) -> Void)?
        var beforeSnapshotRead: (() -> Void)?
        func data(forKey key: String) -> Data? { values[key] as? Data }
        func set(_ value: Any?, forKey key: String) {
            values[key] = value
            onSet?(key)
        }
        func synchronize() -> Bool {
            synchronizationCalls += 1
            return synchronizationSucceeds
        }
        func waitForWrite(to key: String) async throws {
            try await waitForTestEvent { dictionaryRepresentation[key] != nil }
        }
    }

    final class SuspendedScoreCache: ScoreCacheSynchronizing {
        func recover(rows: [ScoreRow], for session: AppStorageSession) async -> Date? { nil }
        let saves = PassthroughSubject<AppStorageSession, Never>()
        var localSaves: AnyPublisher<AppStorageSession, Never> { saves.eraseToAnyPublisher() }
        var changes: AnyPublisher<AppStorageSession, Never> { Empty().eraseToAnyPublisher() }
        var payload = ScoreCacheSyncPayload(
            rows: [ScoreRow(index: 0, headers: ["成绩"], values: ["80"])], updatedAt: nil,
            detailedUpdatedAt: nil)
        var read: CheckedContinuation<ScoreCacheSyncPayload?, Never>?
        var apply: CheckedContinuation<Void, Never>?
        var suspendRead = true
        var suspendApply = false
        var applied = 0
        var failsRead = false
        var failsApply = false
        func syncPayload(for session: AppStorageSession?) async throws -> ScoreCacheSyncPayload? {
            if failsRead { throw ScoreCacheReadError.unreadable }
            if suspendRead {
                suspendRead = false
                return await withCheckedContinuation { read = $0 }
            }
            return payload
        }
        func applySynced(
            _ remote: ScoreCacheSyncPayload, for session: AppStorageSession?,
            replacing expected: ScoreCacheSyncPayload?
        ) async throws -> Bool {
            if failsApply { throw ScoreCacheWriteError.failed }
            if suspendApply {
                suspendApply = false
                await withCheckedContinuation { apply = $0 }
            }
            guard payload == expected else { return false }
            payload = remote
            applied += 1
            return true
        }
        func loadSnapshot(for session: AppStorageSession?) async -> ScoreCacheSnapshot? { nil }
        func save(rows: [ScoreRow], for session: AppStorageSession?) async -> Date? { nil }
        func saveDetailed(rows: [ScoreRow], for session: AppStorageSession?) async -> Date? { nil }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func scoreReconcilePreservesSavesDuringReads(remoteApply: Bool) async throws {
        let cache = SuspendedScoreCache()
        cache.suspendRead = !remoteApply
        cache.suspendApply = remoteApply
        let (sync, defaults, cloud, account) = try context(
            scoreCache: cache, synchronizedDomains: [.scoreCache])
        defer { defaults.removePersistentDomain(forName: preferenceDomain) }
        let old = cache.payload
        let recordKey = key(.scoreCache, account: account)
        if remoteApply {
            cloud.set(
                try ScoreCacheSyncPayloadCodec.encode(
                    ExperimentalPreferenceSyncEnvelope(
                        updatedAt: Date(timeIntervalSince1970: 200), payload: old)),
                forKey: recordKey)
        }
        sync.localValueDidChange(in: .scoreCache)
        if remoteApply {
            // 远端版本高于已记录的本地版本，协调进入挂起的应用阶段。
            cloud.set(
                try ScoreCacheSyncPayloadCodec.encode(
                    ExperimentalPreferenceSyncEnvelope(
                        updatedAt: Date.distantFuture, payload: old)), forKey: recordKey)
        }
        let task = sync.refreshFromCloudIfNeeded()
        try await waitForTestEvent { remoteApply ? cache.apply != nil : cache.read != nil }
        cache.payload = ScoreCacheSyncPayload(
            rows: [ScoreRow(index: 0, headers: ["成绩"], values: ["95"])],
            updatedAt: Date(), detailedUpdatedAt: nil)
        cache.saves.send(account.session)
        if remoteApply { cache.apply?.resume() } else { cache.read?.resume(returning: old) }
        await task?.value
        let uploaded = try sync.decodeScoreCloudEnvelope(
            ExperimentalPreferenceSyncEnvelope<ScoreCacheSyncPayload>.self,
            from: #require(cloud.data(forKey: recordKey)))
        #expect(uploaded.payload == cache.payload)
        #expect(uploaded.payload.rows.first?.values.first?.value == "95")
        #expect(cache.applied == 0)
        let versionKey =
            """
            experimental.preference-cloud-sync.local-updated.\
            \(account.session.accountStorageIdentifier).\
            \(ExperimentalPreferenceSyncDomain.scoreCache.rawValue)
            """
        let recordedVersion = try #require(defaults.object(forKey: versionKey) as? Date)
        #expect(uploaded.updatedAt == recordedVersion)
    }

    func context(
        domain: String? = nil, files: PreferenceMemoryFiles = PreferenceMemoryFiles(),
        scoreCache: (any ScoreCacheSynchronizing)? = nil,
        notificationCenter center: NotificationCenter = NotificationCenter(),
        synchronizedDomains: Set<ExperimentalPreferenceSyncDomain> = Set(
            ExperimentalPreferenceSyncDomain.allCases)
    ) throws -> (ExperimentalPreferenceCloudSync, UserDefaults, MemoryCloud, Account) {
        let domain = domain ?? preferenceDomain
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.removePersistentDomain(forName: domain)
        let account = Account()
        let root = URL(fileURLWithPath: "/preference-sync")
        let settings = AppSettingsStore(defaults: defaults, session: { account.session })
        let stores = AppAccountStores(
            communityMessages: GalleryMessageReadStore(
                files: files, storageRoot: root, defaults: defaults, session: { account.session }),
            composerDrafts: ComposerDraftStore(
                files: files, applicationSupport: root, session: { account.session },
                prepareImageData: ComposerDraftImageCompressor.compress),
            scoreCache: scoreCache
                ?? ScoreCacheStore(
                    files: files, storageRoot: root, defaults: defaults,
                    session: { account.session }),
            scoreFilterPreferences: ScoreFilterPreferenceStore(
                defaults: defaults, session: { account.session }),
            currentSession: { account.session }, scoreSession: { account.session }
        )
        defaults.set(
            true,
            forKey:
                """
                experimental.preference-cloud-sync.enabled.\
                \(account.session.accountStorageIdentifier)
                """
        )
        let cloud = MemoryCloud()
        let sync = ExperimentalPreferenceCloudSync(
            settings: settings, stores: stores, defaults: defaults, cloudStore: cloud,
            scoreEncryption: ScoreCacheSyncEncryption(
                defaults: defaults, credentials: cloud.scoreKeys),
            synchronizedDomains: synchronizedDomains, notificationCenter: center
        )
        return (sync, defaults, cloud, account)
    }

    @Test(.timeLimit(.minutes(1))) func cloudNoticesCanArriveOnBackgroundThreads() async throws {
        let center = NotificationCenter()
        let (sync, defaults, _, _) = try context(notificationCenter: center)
        defer { defaults.removePersistentDomain(forName: preferenceDomain) }
        await Task.detached {
            center.post(
                name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil,
                userInfo: [
                    NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange
                ])
        }.value
        #expect(sync.isEnabled)
        #expect(sync.settings.galleryHiddenUserIDs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func unreadableScoresReportRecoveryReason(applyFailure: Bool) async throws {
        let cache = SuspendedScoreCache()
        cache.suspendRead = false
        cache.failsRead = !applyFailure
        cache.failsApply = applyFailure
        let (sync, defaults, cloud, account) = try context(
            scoreCache: cache, synchronizedDomains: [.scoreCache])
        defer { defaults.removePersistentDomain(forName: preferenceDomain) }
        let remote = ScoreCacheSyncPayload(
            rows: cache.payload.rows, updatedAt: Date(timeIntervalSince1970: 200),
            detailedUpdatedAt: nil)
        if applyFailure {
            cloud.set(
                try ScoreCacheSyncPayloadCodec.encode(
                    ExperimentalPreferenceSyncEnvelope(
                        updatedAt: Date.distantFuture, payload: remote)),
                forKey: key(.scoreCache, account: account))
        }
        await sync.refreshFromCloudIfNeeded()?.value
        #expect(
            sync.syncIssue
                == (applyFailure
                    ? ScoreCacheWriteError.failed.localizedDescription
                    : ScoreCacheReadError.unreadable.localizedDescription))
        #expect((cloud.data(forKey: key(.scoreCache, account: account)) != nil) == applyFailure)
        if applyFailure {
            #expect(
                cache.payload != remote
                    && defaults.object(
                        forKey:
                            """
                            experimental.preference-cloud-sync.local-updated.\
                            \(account.session.accountStorageIdentifier).\
                            \(ExperimentalPreferenceSyncDomain.scoreCache.rawValue)
                            """
                    ) == nil)
        }
        cache.failsRead = false
        cache.failsApply = false
        await sync.refreshFromCloudIfNeeded()?.value
        #expect(
            sync.syncIssue == nil && cloud.data(forKey: key(.scoreCache, account: account)) != nil)
        if applyFailure { #expect(cache.payload == remote) }
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            ExperimentalPreferenceSyncDomain.appSettings, .scoreFilters, .galleryMessageRead,
        ])
    func failedPrefApplyPreservesMergeMetadata(domain: ExperimentalPreferenceSyncDomain)
        async throws
    {
        let files = PreferenceMemoryFiles()
        let (sync, defaults, cloud, account) = try context(
            files: files, synchronizedDomains: [domain])
        defer { defaults.removePersistentDomain(forName: preferenceDomain) }
        let date = Date.distantFuture
        let data: Data
        let prefix: String
        switch domain {
        case .appSettings:
            var payload = AppSettingsSyncPayload(snapshot: AppSettingsSnapshot())
            payload.galleryHideAnonymousContent = true
            data = try JSONEncoder().encode(
                ExperimentalPreferenceSyncEnvelope(updatedAt: date, payload: payload))
            prefix = AppSettingsStore.storageKeyPrefix
        case .scoreFilters:
            var payload = ScoreFilterPreferenceSnapshot()
            payload.selectedTerms = ["remote"]
            data = try JSONEncoder().encode(
                ExperimentalPreferenceSyncEnvelope(updatedAt: date, payload: payload))
            prefix = "score.filter.preferences"
        case .galleryMessageRead:
            var payload = GalleryMessageReadSnapshot()
            payload.seenIDsByType = [GalleryMessageType.comment.rawValue: [1]]
            data = try JSONEncoder().encode(
                ExperimentalPreferenceSyncEnvelope(updatedAt: date, payload: payload))
            prefix = "gallery.message.read.snapshot"
        case .scoreCache: return
        }
        let cloudKey = key(domain, account: account)
        let versionKey =
            """
            experimental.preference-cloud-sync.local-updated.\
            \(account.session.accountStorageIdentifier).\(domain.rawValue)
            """
        let envelopeKey =
            """
            experimental.preference-cloud-sync.local-envelope.\
            \(account.session.accountStorageIdentifier).\(domain.rawValue)
            """
        let version = defaults.object(forKey: versionKey) as? Date
        let envelope = defaults.data(forKey: envelopeKey)
        cloud.set(data, forKey: cloudKey)
        cloud.beforeSnapshotRead = {
            cloud.beforeSnapshotRead = nil
            defaults.set("damaged", forKey: account.session.key(prefix))
            files.setFailures(writing: domain == .galleryMessageRead)
        }
        await sync.refreshFromCloudIfNeeded()?.value
        #expect(sync.syncIssue == PreferenceSyncRecordError.localWriteFailed.localizedDescription)
        #expect(
            defaults.object(forKey: versionKey) as? Date == version
                && defaults.data(forKey: envelopeKey) == envelope)
        #expect(
            cloud.data(forKey: cloudKey) == data
                && defaults.string(forKey: account.session.key(prefix)) == "damaged")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func scoreMutationKeepsObservedRemoteBorder(newRemote: Bool) async throws {
        let (sync, defaults, cloud, account) = try context(synchronizedDomains: [.scoreCache])
        defer { defaults.removePersistentDomain(forName: preferenceDomain) }
        sync.setEnabled(false)
        let remoteDate = Date().addingTimeInterval(600)
        let row = ScoreRow(index: 0, headers: ["成绩"], values: ["80"])
        let remote = ScoreCacheSyncPayload(
            rows: [row], updatedAt: remoteDate, detailedUpdatedAt: nil)
        let cloudKey = key(.scoreCache, account: account)
        cloud.set(
            try ScoreCacheSyncPayloadCodec.encode(
                ExperimentalPreferenceSyncEnvelope(updatedAt: remoteDate, payload: remote)),
            forKey: cloudKey)
        let localRows = [ScoreRow(index: 0, headers: ["成绩"], values: ["95"])]
        #expect(await sync.stores.scoreCache.save(rows: localRows, for: account.session) != nil)
        if newRemote {
            var newer = remote
            newer.rows = [ScoreRow(index: 0, headers: ["成绩"], values: ["99"])]
            cloud.set(
                try ScoreCacheSyncPayloadCodec.encode(
                    ExperimentalPreferenceSyncEnvelope(
                        updatedAt: remoteDate.addingTimeInterval(600), payload: newer)),
                forKey: cloudKey)
        }
        let restored = ExperimentalPreferenceCloudSync(
            settings: sync.settings, stores: sync.stores,
            defaults: defaults, cloudStore: cloud,
            scoreEncryption: ScoreCacheSyncEncryption(
                defaults: defaults, credentials: cloud.scoreKeys),
            synchronizedDomains: [.scoreCache])
        restored.setEnabled(true)
        await restored.refreshFromCloudIfNeeded()?.value
        let payload = try #require(
            try await restored.stores.scoreCache.syncPayload(for: account.session))
        #expect(payload.rows.first?.values.first?.value == (newRemote ? "99" : "95"))
        let published = try restored.decodeScoreCloudEnvelope(
            ExperimentalPreferenceSyncEnvelope<ScoreCacheSyncPayload>.self,
            from: #require(cloud.data(forKey: cloudKey)))
        if !newRemote {
            #expect(published.updatedAt > remoteDate && published.payload.rows == localRows)
        }
        #expect(
            defaults.object(
                forKey:
                    """
                    experimental.preference-cloud-sync.pending-score.\
                    \(account.session.accountStorageIdentifier)
                    """
            ) == nil)
    }

    func lifecycle(
        sync: ExperimentalPreferenceCloudSync, account: Account, displays: ExternalDisplays,
        scheduleCache: ScheduleCache? = nil,
        communityTransport: any HTTPTransport = OfflineTransport(),
        changes: AnyPublisher<AppStorageSession, Never> = Empty().eraseToAnyPublisher(),
        prompts: AppPromptCoordinator = AppPromptCoordinator(),
        loadCourses:
            @escaping @MainActor (AppStorageSession) async -> [String: [ScoreCourseSummary]] = {
                _ in [:]
            }, refreshCloud: @escaping @MainActor () async -> Void = {},
        rebuildLifecycle: @escaping () -> Void = {}
    ) -> AppAccountLifecycle {
        let repository = ScheduleRepository(
            session: { account.session },
            load: { _ in scheduleCache.map(ScheduleCacheLoadResult.loaded) ?? .missing },
            save: { _, _, _ in })
        let service = SemesterStartDateService()
        let schedule = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: RecordingSchedulePlatformActions(),
            newCustomScheduleDraft: { CustomScheduleDraft() })
        let client = HTTPClient(transport: communityTransport, observer: nil)
        let media = AppMedia.makeEnvironment(
            files: PreferenceMemoryFiles(),
            previewStorage: MediaPreviewStorage(files: PreferenceMemoryFiles()),
            defaults: AppFileDirectories.defaults,
            imageHTTPClient: client, avatarHTTPClient: client)
        let session = CommunitySession(
            httpClient: client, baseURL: AppURL.required("https://example.invalid"),
            credentials: {
                CommunityCredentials(
                    identity: .init(accountIdentifier: account.session.accountIdentifier),
                    cookie: "preset")
            }, refresh: { _ in })
        let community = AppCommunityDependencies(
            settings: sync.settings, session: session, checkLogin: { true },
            messages: sync.stores.communityMessages, drafts: sync.stores.composerDrafts,
            submitSuggestion: { _ in }, loadCourseCredits: { [] })
        var localActions = LocalDataActionsSpy().actions
        localActions.rebuildLifecycle = rebuildLifecycle
        return AppAccountLifecycle(
            scheduleViewModel: schedule, community: community, scoreService: OfflineScoreService(),
            transcriptService: OfflineScoreService(),
            diagnosisSchool: NetworkDiagnosisSchool(
                identity: {
                    .init(accountIdentifier: account.session.accountIdentifier, generation: 0)
                },
                currentTerm: { "preset" }, syncCourses: { _ in },
                ddl: { DDLSyncPayload(url: "", events: []) }), settings: sync.settings,
            stores: sync.stores, preferenceCloudSync: sync,
            accountChanges: account.changes.eraseToAnyPublisher(),
            currentIdentity: { account.identity },
            scheduleChanges: changes,
            scheduleCloudSync: ScheduleCloudSyncPresentation(
                currentAccount: { nil }, accountChanges: account.changes.eraseToAnyPublisher()),
            refreshScheduleCloud: refreshCloud,
            isNotificationPermissionDenied: { false }, loadScheduleCourses: loadCourses,
            media: media,
            localData: AppLocalDataService(
                files: PreferenceMemoryFiles(), actions: localActions),
            externalDisplays: displays, prompts: prompts)
    }
}
