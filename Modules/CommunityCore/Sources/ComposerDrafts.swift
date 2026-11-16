import Foundation

public nonisolated struct ComposerImageDraft: Identifiable, Sendable {
    public enum Status: Sendable {
        case uploading
        case compressing
        case prepared
        case uploaded(CommunityImage)
        case failed(String)
    }

    public let id = UUID()
    public var previewData: Data
    public let filename: String
    public var uploadData: Data?
    public var progress: Int = 0
    public var status: Status = .uploading

    public init(
        previewData: Data,
        filename: String,
        uploadData: Data? = nil,
        progress: Int = 0,
        status: Status = .uploading
    ) {
        self.previewData = previewData
        self.filename = filename
        self.uploadData = uploadData
        self.progress = progress
        self.status = status
    }

    /// 上传成功的图片会拿到可提交给发帖接口的 `mid`。
    public var uploadedImage: CommunityImage? {
        guard case .uploaded(let image) = status else { return nil }
        return image
    }

    public var isUploading: Bool {
        if case .uploading = status { return true }
        return false
    }
}

public nonisolated enum ComposerDraftImageGuide {
    public static let maximumBytes = 1 * 1_024 * 1_024
    public static let maximumImageCount = 9
    public static let maximumMetadataBytes = maximumBytes
    public static let maximumLegacyMetadataBytes =
        maximumImageCount * 2 * ((maximumBytes + 2) / 3 * 4) + maximumMetadataBytes
}

public nonisolated struct ComposerImageDraftSnapshot: Codable, Equatable, Sendable {
    public let filename: String
    public let previewData: Data
    public let uploadData: Data?
    public let uploadedImage: CommunityImage?
    public init(
        filename: String, previewData: Data, uploadData: Data?, uploadedImage: CommunityImage? = nil
    ) {
        self.filename = filename
        self.previewData = previewData
        self.uploadData = uploadData
        self.uploadedImage = uploadedImage
    }
}

public nonisolated protocol ComposerDraftSnapshot: Codable, Sendable {
    var images: [ComposerImageDraftSnapshot] { get set }
}

public nonisolated struct GalleryComposerDraftSnapshot: ComposerDraftSnapshot {
    public let title: String
    public let text: String
    public let selectedTags: [String]
    public let customTags: [String]
    public let anonymous: Bool
    public let isPublic: Bool
    public let selectedClaimID: Int
    public var images: [ComposerImageDraftSnapshot]
    public init(
        title: String, text: String, selectedTags: [String], customTags: [String], anonymous: Bool,
        isPublic: Bool, selectedClaimID: Int, images: [ComposerImageDraftSnapshot]
    ) {
        self.title = title
        self.text = text
        self.selectedTags = selectedTags
        self.customTags = customTags
        self.anonymous = anonymous
        self.isPublic = isPublic
        self.selectedClaimID = selectedClaimID
        self.images = images
    }
}

public nonisolated struct DeveloperSuggestionDraftSnapshot: ComposerDraftSnapshot {
    public let text: String
    public var images: [ComposerImageDraftSnapshot]
    public let contact: String
    public let pendingSubmissionMetadata: Data?

    public init(
        text: String,
        images: [ComposerImageDraftSnapshot],
        contact: String = "",
        pendingSubmissionMetadata: Data? = nil
    ) {
        self.text = text
        self.images = images
        self.contact = contact
        self.pendingSubmissionMetadata = pendingSubmissionMetadata
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case images
        case contact
        case pendingSubmissionMetadata
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        images = try container.decode([ComposerImageDraftSnapshot].self, forKey: .images)
        contact = try container.decodeIfPresent(String.self, forKey: .contact) ?? ""
        pendingSubmissionMetadata = try container.decodeIfPresent(
            Data.self, forKey: .pendingSubmissionMetadata)
    }
}

/// 清理操作捕获提交所属账号和草稿版本，异步执行含义由公共契约统一。
public typealias ComposerDraftCleanup = @Sendable () async -> Bool

public nonisolated struct PaperComposerDraftSnapshot: Codable, Equatable, Sendable {
    public let paperID: Int?
    public let anchorUpdatedAt: String?
    public let title: String
    public let intro: String
    public let content: String
    public let anonymous: Bool

    private enum CodingKeys: String, CodingKey {
        case paperID
        case anchorUpdatedAt = "baselineUpdatedAt"
        case title, intro, content, anonymous
    }

    public init(
        paperID: Int?, anchorUpdatedAt: String?, title: String, intro: String, content: String,
        anonymous: Bool
    ) {
        self.paperID = paperID
        self.anchorUpdatedAt = anchorUpdatedAt
        self.title = title
        self.intro = intro
        self.content = content
        self.anonymous = anonymous
    }
}

@MainActor
public protocol PaperComposerDraftStoring: Sendable {
    func savePaper(_ snapshot: PaperComposerDraftSnapshot) async -> Bool
    func loadPaperDrafts() async -> ComposerDraftLoadResult<[PaperComposerDraftSnapshot]>
    func loadPaper(paperID: Int?) async -> ComposerDraftLoadResult<PaperComposerDraftSnapshot>
    func capturePaperRecovery() async -> ComposerDraftCleanup
    func capturePaperCleanup(matching snapshot: PaperComposerDraftSnapshot?) async
        -> ComposerDraftCleanup
}

/// 草稿读取结果保留源文件的恢复状态，保存沿同一结果判断写权限。
public nonisolated enum ComposerDraftLoadResult<Snapshot: Sendable>: Sendable {
    case missing
    case loaded(Snapshot)
    case recovered(Snapshot, unavailableImages: Int)
    case unreadable
    case unsupportedVersion(Int)

    public var snapshot: Snapshot? {
        switch self {
        case .loaded(let snapshot), .recovered(let snapshot, _): snapshot
        case .missing, .unreadable, .unsupportedVersion: nil
        }
    }

    public var allowsWrite: Bool {
        switch self {
        case .missing, .loaded, .recovered: true
        case .unreadable, .unsupportedVersion: false
        }
    }

    public var recoveryMessage: String? {
        switch self {
        case .missing, .loaded: nil
        case .recovered(_, let count): "已恢复文字与可用图片，\(count) 张图片需要重新选择。暂存会保存当前页面内容。"
        case .unreadable: "草稿原文件与图片已保留，保存已暂停。请联系维护者恢复草稿后重试。"
        case .unsupportedVersion: "草稿由其他格式版本保存，原文件与图片已保留。请使用支持该格式的版本恢复草稿。"
        }
    }
}

@MainActor
public protocol GalleryComposerDraftStoring: Sendable {
    func saveGallery(_ snapshot: GalleryComposerDraftSnapshot) async -> Bool
    func loadGallery() async -> ComposerDraftLoadResult<GalleryComposerDraftSnapshot>
    @discardableResult func removeGallery() async -> Bool
    func captureGalleryCleanup() async -> ComposerDraftCleanup
}

@MainActor
public protocol DeveloperSuggestionDraftStoring: Sendable {
    func saveSuggestion(_ snapshot: DeveloperSuggestionDraftSnapshot) async -> Bool
    func loadSuggestion() async -> ComposerDraftLoadResult<DeveloperSuggestionDraftSnapshot>
    @discardableResult func removeSuggestion() async -> Bool
    func captureSuggestionCleanup() async -> ComposerDraftCleanup
}

public nonisolated enum ComposerPublicationKind: String, Codable, CaseIterable, Sendable {
    case gallery, paper
}

public nonisolated enum ComposerPublicationContent: Codable, Equatable, Sendable {
    case gallery(
        title: String, text: String, imageMids: [String], anonymous: Bool, tags: [String],
        claimID: Int, isPublic: Bool)
    case paper(title: String, intro: String, content: String, anonymous: Bool)

    public var kind: ComposerPublicationKind {
        switch self {
        case .gallery: .gallery
        case .paper: .paper
        }
    }
    public var title: String {
        switch self {
        case .gallery(let title, _, _, _, _, _, _), .paper(let title, _, _, _): title
        }
    }
}

public nonisolated struct ComposerPublicationAttempt: Codable, Equatable, Sendable {
    public let id: UUID
    public let accountStorageIdentifier: String
    public let content: ComposerPublicationContent

    public init(accountStorageIdentifier: String, content: ComposerPublicationContent) {
        id = UUID()
        self.accountStorageIdentifier = accountStorageIdentifier
        self.content = content
    }
}

public nonisolated enum ComposerPublicationStart: Sendable {
    case started(ComposerPublicationAttempt)
    case pending(ComposerPublicationAttempt)
}

@MainActor
public protocol ComposerPublicationStoring: Sendable {
    func loadPublication(kind: ComposerPublicationKind, owner: String) async throws
        -> ComposerPublicationAttempt?
    func beginPublication(_ content: ComposerPublicationContent, owner: String) async throws
        -> ComposerPublicationStart
    func finishPublication(_ expected: ComposerPublicationAttempt) async throws -> Bool
    func resetReviewedPublications(owner: String) async throws
}

extension ComposerPublicationStoring {
    public func loadReviewState(kind: ComposerPublicationKind, owner: String) async throws
        -> ComposerPublicationReviewState
    {
        try await loadPublication(kind: kind, owner: owner)
            .map(ComposerPublicationReviewState.pending) ?? .ready
    }

    public func confirmReview(
        _ state: ComposerPublicationReviewState,
        owner: String
    ) async throws {
        switch state {
        case .ready:
            return
        case .pending(let attempt):
            _ = try await finishPublication(attempt)
        case .requiresRecovery:
            try await resetReviewedPublications(owner: owner)
        }
    }
}

public nonisolated enum ComposerPublicationReviewState: Sendable {
    case ready
    case pending(ComposerPublicationAttempt)
    case requiresRecovery

    public var searchTitle: String {
        if case .pending(let attempt) = self { attempt.content.title } else { "" }
    }

    public var needsReview: Bool {
        switch self {
        case .ready: false
        case .pending, .requiresRecovery: true
        }
    }
}
