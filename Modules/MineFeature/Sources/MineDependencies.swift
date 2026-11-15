import CommunityCore
import Observation
import TransportCore

/// 个人主页消费账号概览与用户资料服务。
@MainActor
@Observable
public final class MineDependencies {
    let overview: any MineOverviewServicing
    let profile: any UserProfileServicing
    let deletePoster: (Int) async throws -> Void
    let networkPath: NetworkPathState
    @ObservationIgnored private var cachedOverviewViewModel: MineViewModel?

    func sharedOverviewViewModel() -> MineViewModel {
        if let cachedOverviewViewModel { return cachedOverviewViewModel }
        let model = MineViewModel(service: overview)
        cachedOverviewViewModel = model
        return model
    }

    public func resetForCurrentAccount() {
        cachedOverviewViewModel?.cancelPendingOperations()
        cachedOverviewViewModel = nil
    }

    public init(
        overview: any MineOverviewServicing,
        profile: any UserProfileServicing,
        deletePoster: @escaping (Int) async throws -> Void,
        networkPath: NetworkPathState
    ) {
        self.overview = overview
        self.profile = profile
        self.deletePoster = deletePoster
        self.networkPath = networkPath
    }
}
