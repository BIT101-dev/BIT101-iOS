#if os(iOS)
import SwiftUI
import UIKit

/// 首次使用时创建模型，随视图身份保留；模型自身负责属性观察。
@MainActor
public final class AppViewModelOwner<Model: AnyObject> {
    private let makeModel: () -> Model
    public lazy var model: Model = makeModel()

    public init(_ makeModel: @autoclosure @escaping () -> Model) {
        self.makeModel = makeModel
    }
}

public struct AppWindowLayout: Equatable {
    public var size: CGSize = .zero
    public var isRegularWidth = false
    public var usesAccessibilityText = false
    public var availableWidth: CGFloat?
    public var availableHeight: CGFloat?
    public var interfaceIdiom: UIUserInterfaceIdiom
    public var safeAreaInsets: UIEdgeInsets
    public var divisionX: CGFloat?
    private var windowUsesTopTabBar: Bool?
    private var windowUsesSideToolbar: Bool?
    public init(
        size: CGSize = .zero, isRegularWidth: Bool = false, usesAccessibilityText: Bool = false,
        availableWidth: CGFloat? = nil, availableHeight: CGFloat? = nil,
        interfaceIdiom: UIUserInterfaceIdiom = UIDevice.current.userInterfaceIdiom,
        safeAreaInsets: UIEdgeInsets = .zero, divisionX: CGFloat? = nil
    ) {
        self.size = size
        self.isRegularWidth = isRegularWidth
        self.usesAccessibilityText = usesAccessibilityText
        self.availableWidth = availableWidth
        self.availableHeight = availableHeight
        self.interfaceIdiom = interfaceIdiom
        self.safeAreaInsets = safeAreaInsets
        self.divisionX = divisionX
    }
    public var sidebarWidth: CGFloat {
        hasLandscapeDivision
            ? max((divisionX ?? 0) - safeAreaInsets.left, 0)
            : (availableHeight ?? size.height) * AppDesignSystem.Size.Layout.sidebarAspectRatio
    }
    public var isLandscapeWindow: Bool { size.width > size.height }
    public var hasLandscapeDivision: Bool { divisionX != nil && isLandscapeWindow }
    public var hasHorizontalSystemInsets: Bool {
        safeAreaInsets.left > 0 || safeAreaInsets.right > 0
    }
    public var contentTopInset: CGFloat {
        hasHorizontalSystemInsets && safeAreaInsets.top == 0
            ? AppDesignSystem.Spacing.section : AppDesignSystem.Spacing.none
    }
    public var isLandscape: Bool {
        isRegularWidth && isLandscapeWindow && !usesAccessibilityText
            && (availableWidth ?? size.width)
                >= AppDesignSystem.Size.Layout.landscapeColumnsMinimumWidth
    }
    public var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible()), count: isLandscape ? 2 : 1)
    }
    public var singleColumn: AppWindowLayout {
        var value = self
        value.windowUsesTopTabBar = usesTopTabBar
        value.windowUsesSideToolbar = usesSideToolbar
        value.isRegularWidth = false
        return value
    }
    public var usesExpandedNavigation: Bool {
        isLandscape && size.width >= AppDesignSystem.Size.Layout.expandedNavigationMinimumWidth
    }
    public var usesTopTabBar: Bool {
        if let windowUsesTopTabBar { return windowUsesTopTabBar }
        if #available(iOS 18.0, *) {
            return isRegularWidth && usesOpaqueNavigation
        } else {
            return false
        }
    }
    public var usesBottomTabBar: Bool { !usesTopTabBar && !hasHorizontalSystemInsets }
    public var usesSideToolbar: Bool {
        if let windowUsesSideToolbar { return windowUsesSideToolbar }
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 27.1, *) {
            return hasHorizontalSystemInsets && !isLandscapeWindow && !isRegularWidth
        }
        #endif
        return false
    }
    public var usesOpaqueNavigation: Bool {
        switch interfaceIdiom {
        case .phone: false
        default: true
        }
    }
}

private struct AppWindowLayoutKey: EnvironmentKey {
    static var defaultValue: AppWindowLayout { AppWindowLayout() }
}

extension EnvironmentValues {
    @Entry public var appExpandedNavigation = false
    @Entry public var appPageIsVisible = true
    @Entry public var appUsesNativeToolbarActions = false
    @Entry public var appBrowserHeader: AnyView? = nil
    @Entry public var appFeedRowIsSelected = false
    @Entry public var appContentColumn: AppContentColumn? = nil
    public var appWindowLayout: AppWindowLayout {
        get { self[AppWindowLayoutKey.self] }
        set { self[AppWindowLayoutKey.self] = newValue }
    }
}

public enum AppContentColumn: Equatable { case leading, trailing }

public struct AppPairedPages<First: View, Second: View>: View {
    @Environment(\.appWindowLayout) private var layout
    private let showsFirst: Bool
    private let pairsInLandscape: Bool
    private let first: () -> First
    private let second: () -> Second
    public init(
        showsFirst: Bool, pairsInLandscape: Bool = true,
        @ViewBuilder first: @escaping () -> First, @ViewBuilder second: @escaping () -> Second
    ) {
        self.showsFirst = showsFirst
        self.first = first
        self.second = second
        self.pairsInLandscape = pairsInLandscape
    }
    public var body: some View {
        let isPaired = pairsInLandscape && layout.isLandscape
        if isPaired {
            HStack(spacing: AppDesignSystem.Spacing.none) {
                pane(first, visible: true, clipsColumn: true)
                    .frame(width: layout.hasLandscapeDivision ? layout.sidebarWidth : nil)
                    .environment(\.appContentColumn, .leading)
                Divider()
                pane(second, visible: true, clipsColumn: true)
                    .environment(\.appContentColumn, .trailing)
            }
            .clipShape(pageColumnClip)
        } else {
            ZStack(alignment: .leading) {
                pane(first, visible: showsFirst, clipsColumn: false)
                pane(second, visible: !showsFirst, clipsColumn: false)
            }
            .background(AppDesignSystem.Palette.Background.grouped)
        }
    }
    private func pane<Content: View>(
        _ content: @escaping () -> Content, visible: Bool, clipsColumn: Bool
    ) -> some View {
        AppRetainedPage(isVisible: visible) {
            let page = content().environment(
                \.appWindowLayout, pairsInLandscape ? layout.singleColumn : layout
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if clipsColumn {
                page.clipShape(pageColumnClip)
            } else {
                page
            }
        }
    }
    private var pageColumnClip: AppPageColumnClip {
        AppPageColumnClip(
            topInset: layout.safeAreaInsets.top,
            windowHeight: (layout.availableHeight ?? 0) + layout.safeAreaInsets.top
                + layout.safeAreaInsets.bottom)
    }

}

/// 页面首次访问后保留视图与滚动状态，以统一的淡入淡出切换可见性。
public struct AppRetainedPage<Content: View>: View {
    @Environment(\.appPageIsVisible) private var parentIsVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lifetime = AppPageLifetime()
    private let isVisible: Bool
    private let content: () -> Content

    public init(isVisible: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.isVisible = isVisible
        self.content = content
    }

    public var body: some View {
        Group {
            if lifetime.retainIfVisible(parentIsVisible && isVisible) {
                AppRetainedPageContent(content: content)
                    .environment(\.appPageIsVisible, parentIsVisible && isVisible)
                    .opacity(isVisible ? 1 : 0)
                    .allowsHitTesting(isVisible)
                    .accessibilityHidden(!isVisible)
                    .appPageTransition()
                    .transformPreference(AppHorizontalControlFramesKey.self) { frames in
                        if !isVisible || !parentIsVisible { frames = [] }
                    }
            }
        }
        .animation(AppDesignSystem.Motion.transition(reduceMotion: reduceMotion), value: isVisible)
    }
}

private struct AppRetainedPageContent<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

extension View {
    /// 分区和课表内容统一使用系统淡入淡出。
    public func appPageTransition() -> some View {
        transition(.opacity)
    }
}

/// 保留分栏宽度，并允许顶部与底部绘制延伸至当前窗口。
private nonisolated struct AppPageColumnClip: Shape {
    let topInset: CGFloat
    let windowHeight: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(
            CGRect(
                x: rect.minX, y: rect.minY - topInset, width: rect.width,
                height: max(rect.height, windowHeight) + topInset))
    }
}

public struct AppBrowserLayout<
    Selection: Hashable, Master: View, Detail: View, DefaultDetail: View
>: View {
    @Environment(\.appWindowLayout) private var layout
    @Environment(\.appBrowserHeader) private var header
    @Environment(\.appPageIsVisible) private var isVisible
    @Binding private var selection: Selection?
    @State private var wasLandscapeWindow = false
    private let master: Master
    private let detail: (Selection) -> Detail
    private let defaultDetail: DefaultDetail
    public init(
        selection: Binding<Selection?>, title: String, symbol: String,
        @ViewBuilder master: () -> Master, @ViewBuilder detail: @escaping (Selection) -> Detail
    )
    where DefaultDetail == AppEmptyState {
        self.init(
            selection: selection, master: master,
            defaultDetail: {
                AppEmptyState(title: title, systemImage: symbol, message: "从左侧列表选择内容")
            },
            detail: detail)
    }
    public init(
        selection: Binding<Selection?>, @ViewBuilder master: () -> Master,
        @ViewBuilder defaultDetail: () -> DefaultDetail,
        @ViewBuilder detail: @escaping (Selection) -> Detail
    ) {
        _selection = selection
        self.defaultDetail = defaultDetail()
        self.master = master()
        self.detail = detail
    }
    private var detailPathBinding: Binding<[Selection]> {
        Binding(
            get: { selection.map { [$0] } ?? [] },
            set: { selection = $0.last }
        )
    }

    @ViewBuilder
    private var landscapeDetailStack: some View {
        NavigationStack(path: detailPathBinding) {
            defaultDetail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppDesignSystem.Palette.Background.grouped)
                .appHostedNavigationVisibility(isVisible)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
                .appNativeNavigationBarBackground(isPresented: layout.usesOpaqueNavigation)
                .navigationDestination(for: Selection.self) { selected in
                    detailContent(selected)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .appAccessibilityContainer("browser.detail")
        .environment(\.appContentColumn, .trailing)
        .padding(
            .top,
            header == nil ? AppDesignSystem.Spacing.none : layout.contentTopInset)
    }

    public var body: some View {
        Group {
            if layout.isLandscape {
                HStack(spacing: AppDesignSystem.Spacing.none) {
                    NavigationStack { masterContent }
                        .environment(\.appContentColumn, .leading)
                        .frame(width: layout.sidebarWidth)
                    Divider()
                    landscapeDetailStack
                }
            } else {
                NavigationStack(path: detailPathBinding) {
                    masterContent
                        .environment(\.appPageIsVisible, isVisible && selection == nil)
                        .navigationDestination(for: Selection.self) { selected in
                            detailContent(selected)
                                .appAccessibilityContainer("browser.detail")
                        }
                }
            }
        }
        .padding(.top, header == nil ? layout.contentTopInset : AppDesignSystem.Spacing.none)
        .ignoresSafeArea(.keyboard, edges: layout.isLandscapeWindow ? .bottom : [])
        .background(AppDesignSystem.Palette.Background.grouped)
        .onChange(of: layout.isLandscapeWindow, initial: true) { _, isLandscape in
            if wasLandscapeWindow && !isLandscape {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { selection = nil }
            }
            wasLandscapeWindow = isLandscape
        }
    }

    private var masterContent: some View {
        master.environment(\.appWindowLayout, layout.singleColumn)
            .ignoresSafeArea(.container, edges: layout.isLandscape ? .trailing : [])
            .scrollContentBackground(.hidden)
            .appNavigationSurface(hideTopScrollEdge: true)
            .focusEffectDisabled()
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: AppDesignSystem.Spacing.none) {
                header?.padding(.top, layout.contentTopInset)
                    .background(
                        AppDesignSystem.Palette.Background.grouped, ignoresSafeAreaEdges: .top)
            }
            .appBrowserNavigationBar(isPresented: layout.usesSideToolbar)
            .appAccessibilityContainer("browser.master")
            .appHostedNavigationVisibility(isVisible)
    }

    private func detailContent(_ selected: Selection) -> some View {
        detail(selected)
            .appNavigationSurface()
            .toolbar(.visible, for: .navigationBar)
            .appNativeNavigationBarBackground(isPresented: layout.usesOpaqueNavigation)
            .appPaneBackButton(isPresented: layout.isLandscapeWindow) {
                selection = nil
            }
            .appHostedNavigationVisibility(isVisible)
    }
}

public struct AppBrowserListRow<Content: View>: View {
    @Environment(\.appContentColumn) private var column
    private let isSelected: Bool
    private let action: () -> Void
    private let content: Content
    public init(
        isSelected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> Content
    ) {
        self.isSelected = isSelected
        self.action = action
        self.content = content()
    }
    public var body: some View {
        let showsSelection = isSelected && column == .leading
        Button(action: action) {
            content.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, AppDesignSystem.Spacing.section)
                .contentShape(Rectangle())
        }
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.right")
                .font(AppDesignSystem.Typography.footnoteEmphasis)
                .foregroundStyle(AppDesignSystem.Foreground.tertiary)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(showsSelection ? .isSelected : [])
        .accessibilityIdentifier("ui.app-browser-list-row.action")
        .appInteractiveListRow(isSelected: showsSelection)
    }
}

private struct AppWindowLayoutModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measurement = AppWindowLayout()
    func body(content: Content) -> some View {
        var layout = measurement
        layout.isRegularWidth = horizontalSizeClass == .regular
        layout.usesAccessibilityText = dynamicTypeSize.isAccessibilitySize
        return
            content
            .background(AppWindowSizeReader(onChange: { measurement = $0 }))
            .environment(\.appWindowLayout, layout)
    }
}

private struct AppWindowSizeReader: UIViewRepresentable {
    let onChange: (AppWindowLayout) -> Void
    func makeUIView(context: Context) -> PingView { PingView(onChange: onChange) }
    func updateUIView(_ view: PingView, context: Context) {
        view.onChange = onChange
        view.measure()
    }
    final class PingView: UIView {
        var onChange: (AppWindowLayout) -> Void
        private var lastMeasurement: AppWindowLayout?
        init(onChange: @escaping (AppWindowLayout) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { return nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            measure()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            measure()
        }
        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            measure()
        }
        func measure() {
            guard let window, bounds.width > 0 else { return }
            var divisionX: CGFloat?
            #if !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *) {
                divisionX =
                    window.reservedRegions(kind: .division, options: .includeInactive)
                    .first {
                        $0.frame.height > $0.frame.width && $0.frame.midX > 0
                            && $0.frame.midX < window.bounds.width
                    }?.frame.midX
            }
            #endif
            let value = AppWindowLayout(
                size: window.bounds.size, availableWidth: bounds.width,
                availableHeight: window.safeAreaLayoutGuide.layoutFrame.height,
                interfaceIdiom: window.traitCollection.userInterfaceIdiom,
                safeAreaInsets: window.safeAreaInsets, divisionX: divisionX)
            guard value != lastMeasurement else { return }
            lastMeasurement = value
            Task { @MainActor [weak self] in
                guard let self, lastMeasurement == value else { return }
                onChange(value)
            }
        }
    }
}

extension View {
    public func appPaneBackButton(isPresented: Bool, onBack: @escaping () -> Void) -> some View {
        modifier(AppPaneBackButtonModifier(isPresented: isPresented, onBack: onBack))
    }

    public func appWindowLayout() -> some View { modifier(AppWindowLayoutModifier()) }
    public func appReadableContent(fillsAvailableWidth: Bool = false) -> some View {
        modifier(AppReadableContentModifier(fillsAvailableWidth: fillsAvailableWidth))
    }
    public func appBrowserHeader<Header: View>(
        isPresented: Bool = true, @ViewBuilder content: () -> Header
    ) -> some View {
        environment(\.appBrowserHeader, isPresented ? AnyView(content()) : nil)
    }
    @ViewBuilder public func appNativeNavigationBarBackground(isPresented: Bool) -> some View {
        if isPresented {
            toolbarBackground(AppDesignSystem.Palette.Background.grouped, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
                .appTopScrollEdgeHidden()
        } else {
            self
        }
    }
    @ViewBuilder public func appNativeTabBarBackground(isPresented: Bool) -> some View {
        if isPresented {
            toolbarBackground(AppDesignSystem.Palette.Background.grouped, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
        } else {
            self
        }
    }
    public func appAccessibilitySurface() -> some View {
        overlay(alignment: .topLeading) {
            Color.clear.frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
        }
        .accessibilityElement(children: .contain)
    }
    public func appAccessibilityContainer(_ identifier: String) -> some View {
        appAccessibilitySurface().accessibilityIdentifier(identifier)
    }
}

private struct AppPaneBackButtonModifier: ViewModifier {
    let isPresented: Bool
    let onBack: () -> Void
    func body(content: Content) -> some View {
        content.navigationBarBackButtonHidden(isPresented)
            .toolbar {
                if isPresented {
                    #if !targetEnvironment(macCatalyst)
                    if #available(iOS 27.1, *) {
                        backItem.axisBehavior(.horizontalOnly)
                    } else {
                        backItem
                    }
                    #else
                    backItem
                    #endif
                }
            }
    }
    private var backItem: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("返回", systemImage: "chevron.backward", action: onBack)
                .labelStyle(.titleAndIcon)
                .accessibilityIdentifier("app.pane.back")
        }
    }
}

private struct AppReadableContentModifier: ViewModifier {
    let fillsAvailableWidth: Bool
    func body(content: Content) -> some View {
        content.frame(
            maxWidth: fillsAvailableWidth ? .infinity : AppDesignSystem.Size.Layout.readingWidth
        )
        .frame(maxWidth: .infinity)
        .appNavigationSurface()
    }
}

#endif
