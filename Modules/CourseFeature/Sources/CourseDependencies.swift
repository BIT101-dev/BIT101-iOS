import CommunityCore
import Observation
import TransportCore

/// 课程页面消费列表、详情、课程偏好与学分查询。
@MainActor
@Observable
public final class CourseDependencies {
    let list: any CourseListServicing
    let detail: any CourseDetailServicing
    let preferences: CommunityPreferences
    let networkPath: NetworkPathState
    let loadCourseCredits: @MainActor () async -> [CommunityCourseCredit]
    @ObservationIgnored private var cachedListViewModel: CourseListViewModel?

    public func makeListViewModel() -> CourseListViewModel {
        CourseListViewModel(service: list)
    }

    public func sharedListViewModel() -> CourseListViewModel {
        if let cachedListViewModel { return cachedListViewModel }
        let model = makeListViewModel()
        cachedListViewModel = model
        return model
    }

    public func resetForCurrentAccount() {
        cachedListViewModel?.cancelRefreshOperations()
        cachedListViewModel = nil
    }

    public func makeEvaluationResolver() -> CourseEvaluationResolver {
        CourseEvaluationResolver(service: list)
    }

    public init(
        list: any CourseListServicing,
        detail: any CourseDetailServicing,
        preferences: CommunityPreferences,
        networkPath: NetworkPathState,
        loadCourseCredits: @escaping @MainActor () async -> [CommunityCourseCredit]
    ) {
        self.list = list
        self.detail = detail
        self.preferences = preferences
        self.networkPath = networkPath
        self.loadCourseCredits = loadCourseCredits
    }
}
