import Combine
import CommunityCore
import CommunityTransport
import Foundation
import TransportCore

/// 文章模块网络层错误。
public enum PaperServiceError: LocalizedError {
    case notLoggedIn
    case invalidResponse
    case missingPaper

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return Self.notLoggedInDescription
        case .invalidResponse:
            return Self.invalidResponseDescription
        case .missingPaper:
            return "文章已删除或暂时无法访问。"
        }
    }
}

extension PaperServiceError: CommunityAPIServiceError {
    public static var communityNotLoggedIn: Self { .notLoggedIn }
    public static var communityInvalidResponse: Self { .invalidResponse }
    public static func communityResourceFailure(path: String, message: String?) -> Self? {
        matchesResourceFailure(
            path: path, resource: "papers", message: message, expectedMessage: "文章不存在Orz"
        ) ? .missingPaper : nil
    }
}

public nonisolated struct PaperEditConflict: LocalizedError {
    public let latest: PaperDetail
    public init(latest: PaperDetail) { self.latest = latest }
    public var errorDescription: String? { "文章已有更新。当前编辑内容已保留，请核对最新文章并确认覆盖。" }
}

/// 文章模块网络层。
///
/// 文章列表和详情接口独立于话廊。文章点赞和评论沿用 reaction 接口。
public struct PaperService {
    private let api: CommunityAPIClient<PaperServiceError>
    private let resourceUpdates: CommunityResourceUpdates<CommunitySessionIdentity>
    public var resourceChanges: AnyPublisher<[CommunityResourceMetrics], Never> {
        resourceUpdates.changes
    }

    private let session: CommunitySession
    private let details = PaperDetailRequestStore()

    private struct CreatePaperRequest: Encodable {
        let title: String
        let intro: String
        let content: String
        let anonymous: Bool
        let publicEdit: Bool

        enum CodingKeys: String, CodingKey {
            case title
            case intro
            case content
            case anonymous
            case publicEdit = "public_edit"
        }
    }

    private nonisolated struct CreatePaperResponse: Decodable, Sendable {
        let id: Int
    }

    private struct UpdatePaperRequest: Encodable {
        let title: String
        let intro: String
        let content: String
        let anonymous: Bool
        let publicEdit: Bool
        let lastTime: TimeInterval

        enum CodingKeys: String, CodingKey {
            case title, intro, content, anonymous
            case publicEdit = "public_edit"
            case lastTime = "last_time"
        }
    }

    public init(
        session: CommunitySession,
        resourceUpdates: CommunityResourceUpdates<CommunitySessionIdentity>? = nil
    ) {
        self.resourceUpdates =
            resourceUpdates ?? .init(currentOwner: { session.currentCredentials.identity })
        self.session = session
        api = session.client(errorDomain: "BIT101.Paper")
    }

    /// 拉取文章列表。
    public func fetchPapers(search: String?, order: PaperSortOrder, page: Int) async throws
        -> [PaperSummary]
    {
        let revision = resourceUpdates.beginRead()
        defer { resourceUpdates.finishRead(revision) }
        var queryItems = [URLQueryItem(name: "page", value: String(page))]
        if let search, !search.isEmpty {
            queryItems.append(URLQueryItem(name: "search", value: search))
        }
        if let orderValue = order.requestValue {
            queryItems.append(URLQueryItem(name: "order", value: orderValue))
        }
        let papers: [PaperSummary] = try await api.request(
            path: "papers", queryItems: queryItems, authentication: .optional,
            validate: { papers in
                guard papers.allSatisfy({ $0.id > 0 && $0.hasValidCommunityMetrics }) else {
                    throw PaperServiceError.invalidResponse
                }
            })
        if page == 0 { details.invalidate(ids: Set(papers.map(\.id))) }
        return resourceUpdates.resolve(papers, since: revision)
    }

    /// 读取作者预览交接的文章内容。
    public func cachedPaper(id: Int) async -> PaperDetail? {
        guard !Task.isCancelled else { return nil }
        return details.cachedDetail(id: id, credentials: session.currentCredentials)
    }

    /// 重新确认文章正文及当前账号的交互状态。
    public func fetchPaper(id: Int) async throws -> PaperDetail {
        let credentials = session.currentCredentials
        return try await details.detail(id: id, credentials: credentials) {
            try await self.loadPaper(id: id, credentials: credentials)
        }
    }

    public func fetchPreviewMetadata(id: Int) async throws -> PaperPreviewMetadata {
        let credentials = session.currentCredentials
        return try await details.preview(id: id, credentials: credentials) {
            try await self.loadPaper(id: id, credentials: credentials)
        }
    }

    private func loadPaper(id: Int, credentials: CommunityCredentials) async throws -> PaperDetail {
        let revision = resourceUpdates.beginRead()
        defer { resourceUpdates.finishRead(revision) }
        guard session.currentCredentials.identity == credentials.identity else {
            throw CancellationError()
        }
        let response: CommunityAPIResponse<PaperDetail> = try await api.response(
            path: "papers/\(id)", authentication: .optional,
            validate: { detail in
                guard id > 0, detail.id == id, detail.hasValidCommunityMetrics else {
                    throw PaperServiceError.invalidResponse
                }
            })
        var detail = response.value
        detail.isViewerAuthenticated = response.isAuthenticated
        return resourceUpdates.resolve(detail, since: revision)
    }

    /// 拉取文章评论。
    public func fetchComments(paperID: Int, order: CommunityCommentOrder, page: Int?) async throws
        -> [CommunityComment]
    {
        var queryItems = [
            URLQueryItem(name: "obj", value: "paper\(paperID)"),
            URLQueryItem(name: "order", value: order.rawValue),
        ]
        if let page {
            queryItems.append(URLQueryItem(name: "page", value: String(page)))
        }
        let response: CommunityAPIResponse<[CommunityComment]> = try await api.response(
            path: "reaction/comments",
            queryItems: queryItems, authentication: .optional,
            validate: { comments in
                guard CommunityComment.validatesResponse(comments, for: "paper\(paperID)") else {
                    throw PaperServiceError.invalidResponse
                }
            })
        return response.value.map { $0.settingViewerAuth(response.isAuthenticated) }
    }

    /// 点赞或取消点赞文章。
    public func likePaper(id: Int) async throws -> CommunityLikeResult {
        try await sendLike(objectID: "paper\(id)")
    }

    /// 点赞或取消点赞评论。
    ///
    /// 文章详情评论通过 reaction 接口处理。这个方法为评论点赞提供通用入口。
    public func sendLike(objectID: String) async throws -> CommunityLikeResult {
        defer { details.invalidate() }
        let result: CommunityLikeResult = try await api.request(
            path: "reaction/like",
            method: "POST",
            body: try api.encode(CommunityLikeRequest(obj: objectID)), mutation: .toggle
        )
        resourceUpdates.confirmLike(objectID: objectID, count: result.likeNum)
        return result
    }

    /// 发送文章评论或回复。
    public func createComment(
        objectID: String,
        text: String,
        replyObjectID: String? = nil,
        replyUID: Int? = nil,
        anonymous: Bool = false
    ) async throws -> CommunityComment {
        defer { details.invalidate() }
        let result: CommunityComment = try await api.request(
            path: "reaction/comments",
            method: "POST",
            body: try api.encode(
                CommunityCreateCommentRequest(
                    obj: objectID,
                    text: text,
                    replyObj: replyObjectID,
                    replyUid: replyUID,
                    anonymous: anonymous,
                    imageMids: []
                )
            ),
            mutation: .creation,
            validate: { guard $0.id > 0 else { throw PaperServiceError.invalidResponse } }
        )
        resourceUpdates.invalidateComments(objectID: objectID)
        return result
    }

    /// 新建文章。
    public func createPaper(
        title: String,
        intro: String,
        content: String,
        anonymous: Bool,
        publicEdit: Bool = true
    ) async throws -> Int {
        defer { details.invalidate() }
        let response: CreatePaperResponse = try await api.request(
            path: "papers",
            method: "POST",
            body: try api.encode(
                CreatePaperRequest(
                    title: title,
                    intro: intro,
                    content: content,
                    anonymous: anonymous,
                    publicEdit: publicEdit
                )
            ),
            mutation: .creation,
            validate: { guard $0.id > 0 else { throw PaperServiceError.invalidResponse } }
        )
        return response.id
    }

    public func updatePaper(
        id: Int,
        title: String,
        intro: String,
        content: String,
        anonymous: Bool,
        publicEdit: Bool = true,
        lastUpdatedAt: String
    ) async throws {
        defer { details.invalidate(ids: [id]) }
        guard let version = AppDateText.date(from: lastUpdatedAt) else {
            throw PaperServiceError.invalidResponse
        }
        let identity = session.currentCredentials.identity
        do {
            try await api.requestVoid(
                path: "papers/\(id)",
                method: "PUT",
                body: try api.encode(
                    UpdatePaperRequest(
                        title: title,
                        intro: intro,
                        content: content,
                        anonymous: anonymous,
                        publicEdit: publicEdit,
                        lastTime: version.timeIntervalSince1970
                    )
                )
            )
        } catch {
            let failure = error
            if TaskCancellation.matches(error) || error is HTTPRequestNotSent { throw error }
            guard session.currentCredentials.identity == identity else { throw CancellationError() }
            details.invalidate(ids: [id])
            let latest: PaperDetail
            do { latest = try await fetchPaper(id: id) } catch {
                if TaskCancellation.matches(error) { throw error }
                throw failure
            }
            try Task.checkCancellation()
            guard session.currentCredentials.identity == identity else { throw CancellationError() }
            if latest.title == title, latest.intro == intro, latest.content == content,
                latest.anonymous == anonymous, latest.publicEdit == publicEdit
            {
                return
            }
            guard let latestVersion = AppDateText.date(from: latest.updateTime) else {
                throw PaperServiceError.invalidResponse
            }
            if latestVersion != version { throw PaperEditConflict(latest: latest) }
            throw failure
        }
    }

    public func deletePaper(id: Int) async throws {
        defer { details.invalidate() }
        try await api.requestVoid(path: "papers/\(id)", method: "DELETE")
    }

    /// 删除文章评论或回复。
    public func deleteComment(id: Int) async throws {
        try await api.requestVoid(path: "reaction/comments/\(id)", method: "DELETE")
    }

}
