import CommunityCore

public protocol PaperListServicing: CommunityResourceObserving {
    func fetchPapers(search: String?, order: PaperSortOrder, page: Int) async throws
        -> [PaperSummary]
    func fetchPaper(id: Int) async throws -> PaperDetail
    func fetchPreviewMetadata(id: Int) async throws -> PaperPreviewMetadata
}

public protocol PaperDetailServicing {
    func cachedPaper(id: Int) async -> PaperDetail?
    func fetchPaper(id: Int) async throws -> PaperDetail
    func fetchComments(paperID: Int, order: CommunityCommentOrder, page: Int?) async throws
        -> [CommunityComment]
    func likePaper(id: Int) async throws -> CommunityLikeResult
    func sendLike(objectID: String) async throws -> CommunityLikeResult
    func createComment(
        objectID: String,
        text: String,
        replyObjectID: String?,
        replyUID: Int?,
        anonymous: Bool
    ) async throws -> CommunityComment
    func updatePaper(
        id: Int,
        title: String,
        intro: String,
        content: String,
        anonymous: Bool,
        publicEdit: Bool,
        lastUpdatedAt: String
    ) async throws
    func deletePaper(id: Int) async throws
    func deleteComment(id: Int) async throws
}

extension PaperDetailServicing {
    public func cachedPaper(id: Int) async -> PaperDetail? { nil }
}

public protocol PaperComposerServicing {
    func createPaper(
        title: String, intro: String, content: String, anonymous: Bool, publicEdit: Bool
    ) async throws -> Int
    func updatePaper(
        id: Int, title: String, intro: String, content: String, anonymous: Bool, publicEdit: Bool,
        lastUpdatedAt: String) async throws
}

extension PaperService: PaperListServicing, PaperDetailServicing, PaperComposerServicing {}
