import Combine
import CommunityCore
import CommunityTransport
import Observation
import TransportCore

/// 文章页面按列表、详情和编辑场景注入服务。
@MainActor
@Observable
public final class PaperDependencies {
    let list: any PaperListServicing
    let detail: any PaperDetailServicing
    let composer: any PaperComposerServicing
    let drafts: any PaperComposerDraftStoring & ComposerPublicationStoring
    let networkPath: NetworkPathState
    let currentIdentity: () -> CommunitySessionIdentity
    let hasAuthenticationCredentials: () -> Bool
    let authenticationChanges: AnyPublisher<Void, Never>
    @ObservationIgnored private var cachedSortFeeds: PaperSortFeeds?

    func sharedSortFeeds() -> PaperSortFeeds {
        if let cachedSortFeeds { return cachedSortFeeds }
        let feeds = PaperSortFeeds(service: list)
        cachedSortFeeds = feeds
        return feeds
    }

    public func resetForCurrentAccount() {
        cachedSortFeeds?.models.forEach { $0.cancelRefreshOperations() }
        cachedSortFeeds = nil
    }

    public init(
        list: any PaperListServicing, detail: any PaperDetailServicing,
        composer: any PaperComposerServicing,
        drafts: any PaperComposerDraftStoring & ComposerPublicationStoring,
        networkPath: NetworkPathState, currentIdentity: @escaping () -> CommunitySessionIdentity,
        hasAuthenticationCredentials: @escaping () -> Bool = { false },
        authenticationChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    ) {
        self.list = list
        self.detail = detail
        self.composer = composer
        self.drafts = drafts
        self.networkPath = networkPath
        self.currentIdentity = currentIdentity
        self.hasAuthenticationCredentials = hasAuthenticationCredentials
        self.authenticationChanges = authenticationChanges
    }
}
