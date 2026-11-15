import CourseFeature
import DesignSystemKit
import MediaKit
import ScheduleDomain
import ScoreDomain
import ScoreFeature
import ScorePorts
import SwiftUI

nonisolated enum ScoreSurface: String, CaseIterable, Identifiable, Hashable, Sendable {
    case score
    case course

    var id: String { rawValue }

    var title: String {
        switch self {
        case .score:
            return "成绩"
        case .course:
            return "课程"
        }
    }
}

struct ScoreSurfacePicker: View {
    @Binding private var selection: ScoreSurface
    init(selection: Binding<ScoreSurface>) { _selection = selection }
    var body: some View {
        AppTopSegmentedPicker(title: "成绩内容", selection: $selection) {
            ForEach(ScoreSurface.allCases) { surface in Text(surface.title).tag(surface) }
        }
    }
}

/// 成绩与课程入口共享分区选择与课程路由，各自沿原生浏览分栏呈现。
struct AppScoreSurfaceView: View {
    private let courses: CourseDependencies
    private let transcriptService: any TrustedTranscriptServicing
    private let requestedCourse: Binding<CourseNavigationRequest?>
    private let selection: Binding<ScoreSurface>?
    private let showingCourses: Bool?
    private let identity: [AnyHashable]

    init(
        courses: CourseDependencies, transcriptService: any TrustedTranscriptServicing,
        requestedCourse: Binding<CourseNavigationRequest?> = .constant(nil),
        selection: Binding<ScoreSurface>? = nil,
        showingCourses: Bool? = nil
    ) {
        self.courses = courses
        self.transcriptService = transcriptService
        self.requestedCourse = requestedCourse
        self.selection = selection
        self.showingCourses = showingCourses
        identity = [
            AnyHashable(ObjectIdentifier(courses)),
            AnyHashable(transcriptService.transcriptServiceIdentity),
        ]
    }

    var body: some View {
        AppScoreSurfaceScene(
            courses: courses, transcriptService: transcriptService,
            requestedCourse: requestedCourse,
            selection: selection, showingCourses: showingCourses
        ).id(identity)
    }
}

private struct AppScoreSurfaceScene: View {
    @Environment(AppCommunityDestinations.self) private var destinations
    private let courses: CourseDependencies
    @Environment(ScoreViewModel.self) private var scoreViewModel: ScoreViewModel
    @State private var ownedCourseViewModel: AppViewModelOwner<CourseListViewModel>
    private var courseViewModel: CourseListViewModel { ownedCourseViewModel.model }
    private let transcriptService: any TrustedTranscriptServicing
    @Environment(\.appExpandedNavigation) private var expandedNavigation
    private let showingCourses: Bool?
    @State private var localSurface: ScoreSurface = .score
    @Binding private var externalSurface: ScoreSurface
    private let hasExternalSelection: Bool
    private var selectedSurface: ScoreSurface {
        get { hasExternalSelection ? externalSurface : localSurface }
        nonmutating set {
            if hasExternalSelection {
                externalSurface = newValue
            } else {
                localSurface = newValue
            }
        }
    }
    @Binding private var requestedCourse: CourseNavigationRequest?

    init(
        courses: CourseDependencies,
        transcriptService: any TrustedTranscriptServicing,
        requestedCourse: Binding<CourseNavigationRequest?> = .constant(nil),
        selection: Binding<ScoreSurface>? = nil,
        showingCourses: Bool? = nil
    ) {
        self.courses = courses
        _externalSurface = selection ?? .constant(.score)
        hasExternalSelection = selection != nil
        self.showingCourses = showingCourses
        _ownedCourseViewModel = State(
            initialValue: AppViewModelOwner(courses.sharedListViewModel()))
        self.transcriptService = transcriptService
        _requestedCourse = requestedCourse
    }

    var body: some View {
        pages
            .accessibilityElement(children: .contain)
            .appBrowserHeader(isPresented: !expandedNavigation) {
                ScoreSurfacePicker(selection: surfaceSelection)
            }
            .background(AppDesignSystem.Palette.Background.grouped)
            .task(id: requestedCourse?.id) {
                guard displayedSurface == .course, let requestedCourse else { return }
                selectedSurface = .course
                if requestedCourse.isSearchRequest, let query = requestedCourse.searchQuery {
                    if requestedCourse.searchResults != nil {
                        prepareCourseSurface(requestedCourse)
                    } else {
                        await courseViewModel.search(for: query)
                    }
                    if self.requestedCourse?.id == requestedCourse.id { self.requestedCourse = nil }
                } else {
                    prepareCourseSurface(requestedCourse)
                }
            }
    }

    @ViewBuilder private var pages: some View {
        if showingCourses == nil {
            AppPairedPages(showsFirst: selectedSurface == .score, pairsInLandscape: false) {
                scorePage
            } second: {
                coursePage
            }
        } else if showingCourses == true {
            coursePage
        } else {
            scorePage
        }
    }

    private var scorePage: some View {
        ScoreListPage(
            viewModel: scoreViewModel, transcriptService: transcriptService,
            onSurfaceStep: switchSurface, onSearchCourse: openCourseSearch
        )
        .accessibilityElement(children: .contain).accessibilityIdentifier("home.score-surface")
    }

    private var coursePage: some View {
        CourseBrowserPage(
            viewModel: courseViewModel, dependencies: courses, media: destinations.media,
            profiles: destinations.profiles, selection: detailRequest, onSurfaceStep: switchSurface
        )
        .accessibilityElement(children: .contain).accessibilityIdentifier("home.course-surface")
    }

    private var displayedSurface: ScoreSurface {
        showingCourses.map { $0 ? .course : .score } ?? selectedSurface
    }

    private var detailRequest: Binding<CourseNavigationRequest?> {
        Binding(
            get: { requestedCourse?.isSearchRequest == true ? nil : requestedCourse },
            set: { requestedCourse = $0 })
    }

    /// 成绩记录缺少教师字段时，页面进入课程搜索页，由用户选择具体教师。
    private func openCourseSearch(_ courseName: String) {
        selectedSurface = .course
        requestedCourse = .search(query: courseName)
    }

    private func prepareCourseSurface(_ request: CourseNavigationRequest) {
        guard let query = request.searchQuery,
            let results = request.searchResults
        else { return }
        courseViewModel.applyPreparedSearch(query: query, items: results)
    }

    /// 页面使用受控绑定切换顶部 segmented 分区。
    ///
    /// 点击和滑动切换都调用同一条分区切换路径。
    private var surfaceSelection: Binding<ScoreSurface> {
        Binding(
            get: { selectedSurface },
            set: { newSurface in
                switchSurface(to: newSurface)
            }
        )
    }

    /// 该方法按步长将当前分区切换到相邻分区。
    private func switchSurface(step: Int) -> Bool {
        guard !expandedNavigation else { return false }
        let allSurfaces = ScoreSurface.allCases
        guard let currentIndex = allSurfaces.firstIndex(of: selectedSurface) else { return false }

        let nextIndex = currentIndex + step
        guard allSurfaces.indices.contains(nextIndex) else { return false }

        switchSurface(to: allSurfaces[nextIndex])
        return true
    }

    /// 该方法切换指定分区。
    private func switchSurface(to surface: ScoreSurface) {
        guard surface != selectedSurface else { return }

        selectedSurface = surface
    }
}
