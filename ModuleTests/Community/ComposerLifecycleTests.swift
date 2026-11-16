import BIT101TestSupport
import CommunityCore
import CommunityTransport
import CommunityUI
import Foundation
import MediaKit
import Testing

@testable import GalleryFeature

@MainActor
struct ComposerLifecycleTests {
    @Test(.timeLimit(.minutes(1)), arguments: ["read", "empty", "prepare"])
    func mixedImageImportsKeepValidPhotos(failure: String) async {
        let sources: [@MainActor () async throws -> Data?] = [
            { Data([1]) },
            {
                if failure == "read" { throw CocoaError(.fileReadCorruptFile) }
                return failure == "empty" ? nil : Data([2])
            }, { Data([3]) },
        ]
        let prepare: @MainActor (Data) async throws -> Data = { data in
            if data == Data([2]) { throw CocoaError(.fileReadCorruptFile) }
            return data
        }
        var prepared: [Data] = []
        var failures = 0
        await ImageDataCompressor.importImages(
            from: sources, prepare: prepare, isCurrent: { true },
            onPrepared: { prepared.append($0) }, onFailure: { _ in failures += 1 })
        #expect(prepared == [Data([1]), Data([3])] && failures == 1)
        let images = ComposerImageUploads(
            upload: { data, _ in
                .init(mid: String(data[0]), url: "", lowUrl: "")
            }, prepare: prepare, isCurrentSession: { true })
        await images.addImages(from: sources)
        #expect(images.drafts.map(\.previewData) == prepared && images.errorMessage != nil)
        #expect(images.uploadedImages.map(\.mid) == ["1", "3"] && images.isReadyToSubmit)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func imageImportsStopCancelOrOwnerReplacement(cancel: Bool) async throws {
        let latch = Latch()
        var current = true
        var prepared: [Data] = []
        var failures = 0
        var laterReads = 0
        let task = Task {
            await ImageDataCompressor.importImages(
                from: [
                    {
                        await latch.pause()
                        return Data([1])
                    },
                    {
                        laterReads += 1
                        return Data([2])
                    },
                ], prepare: { $0 }, isCurrent: { current },
                onPrepared: { prepared.append($0) }, onFailure: { _ in failures += 1 })
        }
        defer {
            task.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        if cancel { task.cancel() } else { current = false }
        latch.resume()
        await task.value
        #expect(prepared.isEmpty && failures == 0 && laterReads == 0)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingRetriedLegacyRetainsPreviewBytes() async throws {
        let latch = Latch()
        var received = Data()
        let images = ComposerImageUploads(
            upload: { data, _ in
                received = data
                await latch.pause()
                try Task.checkCancellation()
                return .init(mid: "unexpected", url: "", lowUrl: "")
            }, prepare: { $0 }, isCurrentSession: { true })
        let draft = ComposerImageDraft(
            previewData: Data([7]), filename: "legacy.jpg", status: .failed("重试"))
        images.restore([draft])
        let retry = Task { await images.retry(id: draft.id) }
        defer {
            retry.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        #expect(received == draft.previewData)
        retry.cancel()
        latch.resume()
        await retry.value
        #expect(images.drafts.first?.previewData == draft.previewData && !images.isReadyToSubmit)
        #expect(!images.hasUploadingImages && images.uploadedImages.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func restoringUploadedDraftReusesRemoteImage() async throws {
        let service = Service()
        let drafts = Drafts()
        let original = model(service, drafts: drafts)
        original.title = "图片草稿"
        original.text = "正文"
        await original.addImages(from: [{ Data([7]) }])
        let uploaded = try #require(original.imageDrafts.first?.uploadedImage)
        #expect(await original.saveDraft())
        original.cancelPendingOperations()
        let restored = model(service, drafts: drafts, prepare: { _ in nil })
        await restored.restoreDraft()
        #expect(restored.imageDrafts.first?.uploadedImage == uploaded)
        #expect(restored.draftSnapshot.images.first?.uploadedImage == uploaded)
        #expect(!restored.hasUploadingImages && service.uploads.count == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["task", "transport", "caller"])
    func cancelledImageUploadsRetainBytes(kind: String) async throws {
        let latch = Latch()
        let recovery = UploadRecovery()
        let uploaded = CommunityImage(
            mid: "uploaded", url: "https://example.invalid/image.jpg", lowUrl: "")
        let images = ComposerImageUploads(
            upload: { _, _ in
                if recovery.retrying { return uploaded }
                if kind == "caller" {
                    await latch.pause()
                    try Task.checkCancellation()
                }
                if kind == "transport" { throw URLError(.cancelled) }
                throw CancellationError()
            }, prepare: { $0 }, isCurrentSession: { true })
        let adding = Task { await images.addImages(from: [{ Data([7]) }]) }
        if kind == "caller" {
            try await latch.waitUntilPaused()
            adding.cancel()
            latch.resume()
        }
        await adding.value
        let draft = try #require(images.drafts.first)
        #expect(
            draft.previewData == Data([7]) && !images.hasUploadingImages && !images.isReadyToSubmit)
        if case .failed = draft.status {} else { Issue.record("取消后应提供重试") }
        recovery.retrying = true
        await images.retry(id: draft.id)
        #expect(images.isReadyToSubmit && images.uploadedImages == [uploaded])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func restoredClaimSurvivesEitherCatalogueOrder(loadFirst: Bool) async {
        let service = Service()
        let drafts = Drafts()
        service.claims = [.init(id: 0, text: "无声明")]
        drafts.result = .loaded(
            .init(
                title: "草稿", text: "正文", selectedTags: [], customTags: [],
                anonymous: false, isPublic: true, selectedClaimID: 99, images: []))
        let viewModel = model(service, drafts: drafts)
        if loadFirst { await viewModel.loadClaimsIfNeeded() }
        await viewModel.restoreDraft()
        if !loadFirst { await viewModel.loadClaimsIfNeeded() }
        #expect(viewModel.selectedClaimID == 99 && viewModel.draftSnapshot.selectedClaimID == 99)
        #expect(viewModel.claims.contains { $0.id == 99 })
    }

    @Test(.timeLimit(.minutes(1))) func commentImageDraftsRetainFailedBytes() async {
        let service = Service()
        let identity = Identity()
        let owner = CommunitySessionIdentity(accountIdentifier: "composer-A", generation: 1)
        service.uploadFailures = 1
        let images = ComposerImageUploads(
            upload: { try await service.uploadImage(data: $0, filename: $1) },
            prepare: { $0 }, isCurrentSession: { identity.current == owner })
        await images.addImages(from: [{ Data([7]) }])
        #expect(images.drafts.first?.previewData == Data([7]) && !images.isReadyToSubmit)
        #expect(images.uploadedImages.isEmpty)
        if let id = images.drafts.first?.id { await images.retry(id: id) }
        #expect(images.isReadyToSubmit && images.uploadedImages.first?.mid == "image-2")
        identity.current = .init(accountIdentifier: "composer-B", generation: 2)
        await images.addImages(from: [{ Data([8]) }])
        #expect(images.drafts.count == 1 && service.uploads.count == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func savingRetainsWholeSelection(pausePreparation: Bool) async throws {
        let preparation = Latch()
        let upload = Latch()
        let drafts = Drafts()
        let service = Service()
        service.uploadLatch = upload
        var first = true
        let viewModel = model(
            service, drafts: drafts,
            prepare: { data in
                if pausePreparation && first {
                    first = false
                    await preparation.pause()
                }
                return data
            })
        let adding = Task { await viewModel.addImages(from: [{ Data([7]) }, { Data([8]) }]) }
        defer {
            adding.cancel()
            viewModel.cancelPendingOperations()
            preparation.resume()
            upload.resume()
        }
        if pausePreparation {
            try await preparation.waitUntilPaused()
        } else {
            try await upload.waitUntilPaused()
        }
        #expect(viewModel.hasDraftContent)
        let saving = Task { await viewModel.saveDraft() }
        if pausePreparation {
            await Task.yield()
            #expect(drafts.saveCount == 0)
            preparation.resume()
        }
        #expect(await saving.value)
        #expect(drafts.result.snapshot?.images.map(\.previewData) == [Data([7]), Data([8])])
        viewModel.cancelPendingOperations()
        preparation.resume()
        upload.resume()
        await adding.value
    }

    @Test(.timeLimit(.minutes(1))) func editingKeepsExistingClaimOutsideCatalogue() async {
        let service = Service()
        service.claims = [.init(id: 0, text: "无声明")]
        let original = poster()
        let viewModel = model(service, editing: original)
        await viewModel.loadClaimsIfNeeded()
        #expect(viewModel.selectedClaimID == original.claim.id && !viewModel.hasUnsavedEdits)
        #expect(
            viewModel.claims.contains {
                $0.id == original.claim.id && $0.text == original.claim.text
            })
    }

    private final class UploadRecovery { var retrying = false }

    private final class Latch {
        private var pending: CheckedContinuation<Void, Never>?
        func pause() async {
            await withCheckedContinuation { pending = $0 }
        }
        func waitUntilPaused() async throws {
            try await waitForTestEvent { pending != nil }
        }
        func resume() {
            pending?.resume()
            pending = nil
        }
    }

    private final class Identity {
        var current = CommunitySessionIdentity(accountIdentifier: "composer-A", generation: 1)
    }

    private final class Drafts: GalleryComposerDraftStoring, ComposerPublicationStoring {
        private var publications: [String: [String: ComposerPublicationAttempt]] = [:]
        func loadPublication(kind: ComposerPublicationKind, owner: String) async throws
            -> ComposerPublicationAttempt?
        { publications[owner]?[kind.rawValue] }
        func beginPublication(_ content: ComposerPublicationContent, owner: String) async throws
            -> ComposerPublicationStart
        {
            if let current = publications[owner]?[content.kind.rawValue] {
                return .pending(current)
            }
            let attempt = ComposerPublicationAttempt(
                accountStorageIdentifier: owner, content: content)
            publications[owner, default: [:]][content.kind.rawValue] = attempt
            return .started(attempt)
        }
        func finishPublication(_ expected: ComposerPublicationAttempt) async throws -> Bool {
            let owner = expected.accountStorageIdentifier
            let kind = expected.content.kind.rawValue
            guard let current = publications[owner]?[kind] else { return true }
            guard current == expected else { return false }
            publications[owner]?[kind] = nil
            return true
        }
        func resetReviewedPublications(owner: String) async throws { publications[owner] = nil }
        var result: ComposerDraftLoadResult<GalleryComposerDraftSnapshot> = .missing
        var loadCount = 0
        var saveCount = 0
        var cleanupCount = 0
        var cleanupAttempts = 0
        var removalCount = 0
        var revision = 0
        var failsSaving = false
        var failsRemoval = false
        var readLatch: Latch?
        var saveLatch: Latch?
        var removalLatch: Latch?
        func loadGallery() async -> ComposerDraftLoadResult<GalleryComposerDraftSnapshot> {
            loadCount += 1
            let result = result
            let latch = readLatch
            readLatch = nil
            await latch?.pause()
            return result
        }
        func saveGallery(_ snapshot: GalleryComposerDraftSnapshot) async -> Bool {
            saveCount += 1
            let latch = saveLatch
            saveLatch = nil
            await latch?.pause()
            guard !failsSaving, result.allowsWrite else { return false }
            revision += 1
            result = .loaded(snapshot)
            return true
        }
        func removeGallery() async -> Bool {
            removalCount += 1
            let latch = removalLatch
            removalLatch = nil
            await latch?.pause()
            guard !failsRemoval else { return false }
            revision += 1
            result = .missing
            return true
        }
        func captureGalleryCleanup() async -> ComposerDraftCleanup {
            let captured = revision
            return { await self.removeSubmittedRevision(captured) }
        }
        private func removeSubmittedRevision(_ captured: Int) -> Bool {
            cleanupAttempts += 1
            guard revision == captured else { return true }
            guard !failsRemoval else { return false }
            cleanupCount += 1
            revision += 1
            result = .missing
            return true
        }
    }

    private final class Service: GalleryComposerServicing {
        struct Payload {
            let id: Int?
            let title: String
            let text: String
            let mids: [String]
            let tags: [String]
            let anonymous: Bool
            let claimID: Int
            let isPublic: Bool
            let plugins: String
        }
        var claims = [CommunityClaim(id: 3, text: "声明"), CommunityClaim(id: 0, text: "无声明")]
        var failsClaims = false
        var failsSubmission = false
        var unknownSubmission = false
        var uploadFailures = 0
        var claimsCount = 0
        var uploads: [Data] = []
        var submissions: [Payload] = []
        var uploadLatch: Latch?
        var submissionLatch: Latch?
        var claimsLatch: Latch?
        func fetchClaims() async throws -> [CommunityClaim] {
            claimsCount += 1
            let latch = claimsLatch
            claimsLatch = nil
            await latch?.pause()
            if failsClaims { throw URLError(.notConnectedToInternet) }
            return claims
        }
        func uploadImage(data: Data, filename: String) async throws -> CommunityImage {
            uploads.append(data)
            let latch = uploadLatch
            uploadLatch = nil
            await latch?.pause()
            if uploadFailures > 0 {
                uploadFailures -= 1
                throw URLError(.networkConnectionLost)
            }
            return CommunityImage(
                mid: "image-\(uploads.count)", url: "https://example.invalid/image.jpg", lowUrl: "")
        }
        func createPoster(
            title: String, text: String, imageMids: [String], anonymous: Bool, tags: [String],
            claimID: Int, isPublic: Bool
        ) async throws -> Int {
            try await send(
                .init(
                    id: nil, title: title, text: text, mids: imageMids, tags: tags,
                    anonymous: anonymous, claimID: claimID, isPublic: isPublic, plugins: "[]"))
            return 42
        }
        func updatePoster(
            id: Int, title: String, text: String, imageMids: [String], plugins: String,
            anonymous: Bool, tags: [String], claimID: Int, isPublic: Bool
        ) async throws {
            try await send(
                .init(
                    id: id, title: title, text: text, mids: imageMids, tags: tags,
                    anonymous: anonymous, claimID: claimID, isPublic: isPublic, plugins: plugins))
        }
        private func send(_ payload: Payload) async throws {
            submissions.append(payload)
            let latch = submissionLatch
            submissionLatch = nil
            await latch?.pause()
            if failsSubmission { throw URLError(.notConnectedToInternet) }
            if unknownSubmission {
                throw CommunityCreateOutcomeUnknown(underlying: URLError(.networkConnectionLost))
            }
        }
    }

    private func model(
        _ service: Service = Service(), drafts: Drafts = Drafts(), identity: Identity = Identity(),
        editing: GalleryPosterDetail? = nil, uploader: Service? = nil,
        prepare: @escaping (Data) async -> Data? = { $0 }
    ) -> GalleryComposerViewModel {
        GalleryComposerViewModel(
            editingPoster: editing, service: service, images: uploader ?? service, drafts: drafts,
            currentIdentity: { identity.current }, prepareImageData: prepare)
    }
    private func valid(_ model: GalleryComposerViewModel) {
        model.title = " 标题 "
        model.text = " 正文 "
        model.selectedTags = ["校园", "生活"]
    }
    private func snapshot() -> GalleryComposerDraftSnapshot {
        .init(
            title: "草稿标题", text: "草稿正文", selectedTags: ["校园"], customTags: ["自定义"], anonymous: true,
            isPublic: false, selectedClaimID: 3,
            images: [.init(filename: "saved.jpg", previewData: Data([7]), uploadData: nil)])
    }
    private func poster(images: [CommunityImage] = [], plugins: String = "[]")
        -> GalleryPosterDetail
    {
        .init(
            anonymous: true, claim: .init(id: 3, text: "声明"), commentNum: 0, createTime: "",
            editTime: "", id: 42,
            images: images, like: false, likeNum: 0, own: true, plugins: plugins, public: false,
            tags: ["校园", "生活"], text: "帖子正文", title: "帖子标题", updateTime: "",
            user: .placeholder(id: 1, nickname: "作者"))
    }

    @Test func tagEditingNormalizesSharesLimitLimit() {
        let viewModel = model()
        #expect(viewModel.hasDraftContent == false)
        viewModel.selectedTags = [" 校园 ", "生活"]
        viewModel.customTagDrafts = [.init(text: "校园"), .init(text: " "), .init(text: " 自定义 ")]
        #expect(viewModel.combinedTags() == ["校园", "生活", "自定义"])
        viewModel.customTagDrafts = []
        viewModel.selectedTags = (0..<10).map(String.init)
        viewModel.toggleTag("额外")
        viewModel.addCustomTagDraft()
        #expect(viewModel.selectedTags.count == 10)
        #expect(viewModel.customTagDrafts.isEmpty)
        viewModel.toggleTag("0")
        viewModel.addCustomTagDraft()
        let id = viewModel.customTagDrafts[0].id
        viewModel.removeCustomTagDraft(id: id)
        #expect(viewModel.customTagDrafts.isEmpty)
        #expect(viewModel.hasDraftContent)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["title", "text", "tags"])
    func requiredInputsStayInTheEditor(_ field: String) async {
        let service = Service()
        let viewModel = model(service)
        valid(viewModel)
        if field == "title" { viewModel.title = " " }
        if field == "text" { viewModel.text = " " }
        if field == "tags" { viewModel.selectedTags = ["校园"] }
        #expect(await viewModel.submit() == false)
        #expect(viewModel.alert?.allowsDiagnostics == false)
        #expect(service.submissions.isEmpty)
        #expect(viewModel.isSubmitting == false)
    }

    @Test(.timeLimit(.minutes(1))) func claimsAreSortedSelectedAndLoadedOnce() async {
        let service = Service()
        let viewModel = model(service)
        viewModel.selectedClaimID = 99
        await viewModel.loadClaimsIfNeeded()
        await viewModel.loadClaimsIfNeeded()
        #expect(viewModel.claims.map(\.id) == [0, 3])
        #expect(viewModel.selectedClaimID == 0)
        #expect(service.claimsCount == 1)
        #expect(viewModel.isLoadingClaims == false)
    }

    @Test(.timeLimit(.minutes(1))) func claimFailuresAllowAnotherAttempt() async {
        let service = Service()
        service.failsClaims = true
        let viewModel = model(service)
        await viewModel.loadClaimsIfNeeded()
        #expect(viewModel.claims.map(\.id) == [0])
        #expect(viewModel.alert == nil && viewModel.claimsLoadError != nil)
        service.failsClaims = false
        service.claims = []
        await viewModel.loadClaimsIfNeeded()
        #expect(service.claimsCount == 2 && viewModel.claimsLoadError == nil)
        #expect(viewModel.claims.map(\.id) == [0])
    }

    @Test(.timeLimit(.minutes(1))) func draftRestoreOwnsFieldsImages() async {
        let drafts = Drafts()
        drafts.result = .loaded(snapshot())
        let viewModel = model(drafts: drafts, prepare: { Data([42]) + $0 })
        #expect(await viewModel.checkDraftOnAppear())
        #expect(await viewModel.checkDraftOnAppear() == false)
        #expect(drafts.loadCount == 1)
        await viewModel.restoreDraft()
        #expect(viewModel.title == "草稿标题")
        #expect(viewModel.combinedTags() == ["校园", "自定义"])
        #expect(viewModel.anonymous && viewModel.isPublic == false)
        #expect(viewModel.selectedClaimID == 3)
        #expect(viewModel.imageDrafts.first?.uploadData == Data([42, 7]))
        #expect(viewModel.imageDrafts.first?.uploadedImage == nil)
        #expect(viewModel.draftSnapshot.customTags == ["自定义"])
        #expect(await viewModel.saveDraft())
        #expect(drafts.result.snapshot?.images.first?.uploadData == Data([42, 7]))
    }

    @Test(.timeLimit(.minutes(1))) func recoveryPausesSavingPreservesLiveEditing() async {
        for result: ComposerDraftLoadResult<GalleryComposerDraftSnapshot> in [
            .unreadable, .unsupportedVersion(2),
        ] {
            let drafts = Drafts()
            drafts.result = result
            let viewModel = model(drafts: drafts)
            valid(viewModel)
            #expect(await viewModel.checkDraftOnAppear() == false)
            await viewModel.restoreDraft()
            #expect(await viewModel.saveDraft() == false)
            #expect(viewModel.alert?.title == "发帖草稿恢复需要处理")
            #expect(viewModel.title == " 标题 ")
            #expect(drafts.saveCount == 1)
            #expect(await viewModel.discardDraft())
            #expect(await viewModel.saveDraft())
        }
    }

    @Test(.timeLimit(.minutes(1))) func failedDiscardPreservesDraft() async {
        let drafts = Drafts()
        drafts.result = .loaded(snapshot())
        drafts.failsRemoval = true
        let viewModel = model(drafts: drafts)
        valid(viewModel)
        #expect(await viewModel.discardDraft() == false)
        #expect(drafts.result.snapshot != nil && viewModel.title == " 标题 ")
        #expect(viewModel.alert?.title == "草稿清理遇到问题")
        drafts.failsRemoval = false
        #expect(await viewModel.discardDraft())
        #expect(drafts.result.snapshot == nil && drafts.result.allowsWrite)
    }

    @Test(.timeLimit(.minutes(1))) func failedSavesKeepTheCurrentEditorState() async {
        let drafts = Drafts()
        drafts.failsSaving = true
        let viewModel = model(drafts: drafts)
        valid(viewModel)
        #expect(await viewModel.saveDraft() == false)
        #expect(viewModel.alert?.title == "草稿暂存遇到问题")
        #expect(viewModel.text == " 正文 ")
        #expect(viewModel.isSavingDraft == false)
    }

    @Test(.timeLimit(.minutes(1))) func successfulCreationUsesSelectedUploader() async throws {
        let service = Service()
        let uploader = Service()
        let drafts = Drafts()
        let viewModel = model(
            service, drafts: drafts, uploader: uploader, prepare: { Data([42]) + $0 })
        valid(viewModel)
        await viewModel.addImages(from: [{ Data([7]) }])
        #expect(uploader.uploads == [Data([42, 7])])
        #expect(service.uploads.isEmpty)
        #expect(await viewModel.submit())
        #expect(service.submissions.first?.title == "标题")
        #expect(service.submissions.first?.text == "正文")
        #expect(service.submissions.first?.mids == ["image-1"])
        try await waitForTestEvent { drafts.cleanupCount == 1 }
        #expect(drafts.cleanupCount == 1)
        #expect(viewModel.isSubmitting == false)
    }

    @Test(.timeLimit(.minutes(1))) func confirmedPublishCompletes() async throws {
        let service = Service()
        let drafts = Drafts()
        drafts.failsRemoval = true
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        #expect(await viewModel.submit())
        try await waitForTestEvent { drafts.cleanupAttempts == 1 }
        #expect(service.submissions.count == 1 && viewModel.submitTitle == "已发布")
        #expect(viewModel.hasPublishedContent && !viewModel.isBusy)
        #expect(await viewModel.saveDraft() == false)
        #expect(await viewModel.discardDraft() == false)
        #expect(await viewModel.submit())
        #expect(service.submissions.count == 1 && drafts.cleanupCount == 0)
    }

    @Test(.timeLimit(.minutes(1))) func editingPostsPreservesNewPostDrafts() async {
        let drafts = Drafts()
        drafts.result = .loaded(snapshot())
        let service = Service()
        let image = CommunityImage(
            mid: "existing", url: "https://example.invalid/image.jpg", lowUrl: "")
        let viewModel = model(
            service, drafts: drafts,
            editing: poster(
                images: [image], plugins: #"[{"type":"future","data":{"value":"preserved"}}]"#))
        #expect(viewModel.title == "帖子标题")
        #expect(viewModel.hasUnsavedEdits == false)
        viewModel.title = "修改标题"
        #expect(viewModel.hasUnsavedEdits)
        viewModel.title = "帖子标题"
        #expect(viewModel.hasUnsavedEdits == false)
        #expect(viewModel.anonymous && viewModel.isPublic == false)
        #expect(await viewModel.checkDraftOnAppear() == false)
        await viewModel.restoreDraft()
        #expect(viewModel.title == "帖子标题")
        #expect(await viewModel.saveDraft() == false)
        #expect(await viewModel.submit())
        #expect(service.submissions.first?.id == 42)
        #expect(service.submissions.first?.mids == ["existing"])
        #expect(
            service.submissions.first?.plugins
                == #"[{"type":"future","data":{"value":"preserved"}}]"#)
        #expect(drafts.cleanupCount == 0)
        #expect(drafts.result.snapshot?.title == "草稿标题")
        viewModel.removeExistingImage(id: image.id)
        #expect(viewModel.existingImages.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func failedSubmissionsPreserveDrafts() async {
        let service = Service()
        service.failsSubmission = true
        let drafts = Drafts()
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        #expect(await viewModel.submit() == false)
        #expect(drafts.cleanupCount == 0)
        #expect(viewModel.alert?.title == "发布失败")
        #expect(viewModel.isSubmitting == false)
        service.failsSubmission = false
        #expect(await viewModel.submit())
        #expect(service.submissions.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func uncertainCreationPreservesDraft() async {
        let service = Service()
        service.unknownSubmission = true
        let drafts = Drafts()
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        #expect(await viewModel.submit() == false)
        service.unknownSubmission = false
        #expect(await viewModel.submit() == false)
        #expect(service.submissions.count == 1 && drafts.cleanupCount == 0)
        #expect(viewModel.alert?.title == "发布结果待确认" && !viewModel.isSubmitting)
        #expect(await viewModel.saveDraft())
        let reopened = model(service, drafts: drafts)
        await reopened.restoreDraft()
        #expect(await reopened.submit() == false)
        #expect(service.submissions.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func imageFailuresAreRetryable() async {
        let service = Service()
        service.uploadFailures = 1
        let viewModel = model(service)
        valid(viewModel)
        await viewModel.addImages(from: [{ Data([7]) }])
        #expect(await viewModel.submit() == false)
        let id = viewModel.imageDrafts[0].id
        await viewModel.retryImageUpload(id: id)
        #expect(viewModel.imageDrafts[0].uploadedImage?.mid == "image-2")
        await viewModel.addImages(from: (0..<12).map { value in { Data([UInt8(value)]) } })
        #expect(viewModel.imageDrafts.count == 9)
        viewModel.removeImageDraft(id: id)
        #expect(viewModel.imageDrafts.count == 8)
        await viewModel.retryImageUpload(id: id)
        let full = model(
            editing: poster(images: (0..<9).map { .init(mid: String($0), url: "", lowUrl: "") }))
        await full.addImages(from: [{ Data([7]) }])
        #expect(full.imageDrafts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func suspendedImagePreparationKeepsResponsive() async throws {
        let latch = Latch()
        let service = Service()
        let viewModel = model(
            service,
            prepare: { data in
                await latch.pause()
                return Data([42]) + data
            })
        let adding = Task { await viewModel.addImages(from: [{ Data([7]) }]) }
        defer {
            adding.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        viewModel.title = "继续编辑"
        #expect(viewModel.isAddingImages)
        adding.cancel()
        latch.resume()
        await adding.value
        #expect(viewModel.title == "继续编辑")
        #expect(viewModel.imageDrafts.isEmpty)
        #expect(viewModel.isAddingImages == false)
        #expect(service.uploads.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func imagePreparationFailures() async {
        let viewModel = model(prepare: { _ in nil })
        await viewModel.addImages(from: [{ Data([7]) }, { nil }, { throw URLError(.cancelled) }])
        #expect(viewModel.imageDrafts.isEmpty)
        #expect(viewModel.isAddingImages == false)
        #expect(viewModel.alert?.title == "图片添加失败")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["read", "prepare"], [false, true])
    func draftRestoreOwnsEditorAcrossSuspension(stage: String, cancelled: Bool) async throws {
        let latch = Latch()
        let drafts = Drafts()
        let service = Service()
        drafts.result = .loaded(snapshot())
        if stage == "read" { drafts.readLatch = latch }
        let viewModel = model(
            service, drafts: drafts,
            prepare: { data in
                if stage == "prepare" { await latch.pause() }
                return data
            })
        valid(viewModel)
        let previousTitle = viewModel.title
        let restoring = Task { await viewModel.restoreDraft() }
        defer {
            restoring.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        #expect(viewModel.isRestoringDraft && viewModel.isBusy)
        #expect(viewModel.title == previousTitle && viewModel.imageDrafts.isEmpty)
        await viewModel.restoreDraft()
        await viewModel.addImages(from: [
            {
                Issue.record("Images entered during draft restoration")
                return Data([9])
            }
        ])
        #expect(await viewModel.saveDraft() == false)
        #expect(await viewModel.discardDraft() == false)
        #expect(await viewModel.submit() == false)
        #expect(drafts.loadCount == 1 && drafts.saveCount == 0 && drafts.removalCount == 0)
        #expect(service.uploads.isEmpty && service.submissions.isEmpty)
        if cancelled { viewModel.cancelPendingOperations() }
        latch.resume()
        await restoring.value
        #expect(!viewModel.isRestoringDraft && !viewModel.isBusy)
        if cancelled {
            #expect(viewModel.title == previousTitle && viewModel.imageDrafts.isEmpty)
        } else {
            #expect(viewModel.title == snapshot().title && viewModel.imageDrafts.count == 1)
            await viewModel.retryImageUpload(id: viewModel.imageDrafts[0].id)
            #expect(service.uploads.count == 1 && viewModel.imageDrafts[0].uploadedImage != nil)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["save", "publish", "discard"])
    func savingPublish(first: String) async throws {
        let latch = Latch()
        let drafts = Drafts()
        let service = Service()
        if first == "save" {
            drafts.saveLatch = latch
        } else if first == "publish" {
            service.submissionLatch = latch
        } else {
            drafts.removalLatch = latch
        }
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        let pending = Task {
            if first == "save" { return await viewModel.saveDraft() }
            if first == "publish" { return await viewModel.submit() }
            return await viewModel.discardDraft()
        }
        defer {
            pending.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        #expect(viewModel.isBusy)
        #expect(await viewModel.discardDraft() == false)
        #expect(await viewModel.submit() == false)
        #expect(await viewModel.saveDraft() == false)
        #expect(service.submissions.count == (first == "publish" ? 1 : 0))
        #expect(drafts.saveCount == (first == "save" ? 1 : 0))
        #expect(drafts.removalCount == (first == "discard" ? 1 : 0))
        latch.resume()
        #expect(await pending.value)
        #expect(viewModel.isBusy == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func duplicateSubmissionUsesOneCapturedPayload() async throws {
        let latch = Latch()
        let service = Service()
        service.submissionLatch = latch
        let drafts = Drafts()
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        let pending = Task { await viewModel.submit() }
        defer {
            pending.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        #expect(await viewModel.submit() == false)
        viewModel.title = "后续编辑"
        #expect(await drafts.saveGallery(snapshot()))
        latch.resume()
        #expect(await pending.value)
        #expect(service.submissions.count == 1)
        #expect(service.submissions[0].title == "标题")
        #expect(drafts.result.snapshot?.title == "草稿标题")
    }

    @Test(.timeLimit(.minutes(1)))
    func removedImagesAndRetriesHonorActiveUpload() async throws {
        let latch = Latch()
        let service = Service()
        service.uploadLatch = latch
        let viewModel = model(service)
        let pending = Task { await viewModel.addImages(from: [{ Data([7]) }]) }
        defer {
            pending.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        let id = viewModel.imageDrafts[0].id
        await viewModel.retryImageUpload(id: id)
        #expect(service.uploads.count == 1)
        viewModel.removeImageDraft(id: id)
        latch.resume()
        await pending.value
        #expect(viewModel.imageDrafts.isEmpty)
        #expect(viewModel.isAddingImages == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func pageCancelStopsPublish() async throws {
        let latch = Latch()
        let service = Service()
        service.uploadLatch = latch
        let viewModel = model(service)
        let pending = Task { await viewModel.addImages(from: [{ Data([7]) }]) }
        defer {
            pending.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        viewModel.cancelPendingOperations()
        latch.resume()
        await pending.value
        #expect(viewModel.imageDrafts[0].uploadedImage == nil)
        #expect(viewModel.hasUploadingImages == false)
        await viewModel.retryImageUpload(id: viewModel.imageDrafts[0].id)
        #expect(viewModel.imageDrafts[0].uploadedImage != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func accountRoundTripsDiscardLateSubmission() async throws {
        let identity = Identity()
        let drafts = Drafts()
        drafts.result = .loaded(snapshot())
        let readLatch = Latch()
        drafts.readLatch = readLatch
        let viewModel = model(drafts: drafts, identity: identity)
        let pending = Task { await viewModel.restoreDraft() }
        defer {
            pending.cancel()
            readLatch.resume()
        }
        try await readLatch.waitUntilPaused()
        identity.current = .init(accountIdentifier: "composer-B", generation: 2)
        identity.current = .init(accountIdentifier: "composer-A", generation: 3)
        readLatch.resume()
        await pending.value
        #expect(viewModel.title.isEmpty)
        #expect(await viewModel.saveDraft() == false)
        #expect(await viewModel.discardDraft() == false)
        #expect(await viewModel.submit() == false)
        #expect(drafts.removalCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledSubmissionRetainsDraft() async throws {
        let latch = Latch()
        let service = Service()
        service.submissionLatch = latch
        let drafts = Drafts()
        let viewModel = model(service, drafts: drafts)
        valid(viewModel)
        let pending = Task { await viewModel.submit() }
        defer {
            pending.cancel()
            latch.resume()
        }
        try await latch.waitUntilPaused()
        pending.cancel()
        latch.resume()
        #expect(await pending.value == false)
        #expect(drafts.cleanupCount == 0)
        #expect(viewModel.alert == nil)
        #expect(viewModel.isSubmitting == false)
    }
}
