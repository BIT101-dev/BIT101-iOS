#if os(iOS)
import SwiftUI
import UIKit

/// 公共卡片容器。页面通过变体表达布局差异，背景、圆角和内边距由组件统一处理。
public enum AppCardVariant {
    case standard
    case compact
    case secondaryGrouped

    var background: Color {
        switch self {
        case .standard, .compact:
            return AppDesignSystem.Palette.Background.secondary
        case .secondaryGrouped:
            return AppDesignSystem.Palette.Background.secondaryGrouped
        }
    }

    var radius: CGFloat {
        switch self {
        case .standard:
            return AppDesignSystem.Radius.grouped
        case .compact, .secondaryGrouped:
            return AppDesignSystem.Radius.card
        }
    }

    var padding: CGFloat {
        switch self {
        case .standard:
            return AppDesignSystem.Spacing.content
        case .compact:
            return AppDesignSystem.Spacing.regular
        case .secondaryGrouped:
            return AppDesignSystem.Spacing.content
        }
    }
}

public struct AppCard<Content: View>: View {
    private let variant: AppCardVariant
    private let content: Content

    public init(
        variant: AppCardVariant = .standard,
        @ViewBuilder content: () -> Content
    ) {
        self.variant = variant
        self.content = content()
    }

    public var body: some View {
        content
            .padding(variant.padding)
            .background(
                variant.background,
                in: AppDesignSystem.roundedRectangle(variant.radius)
            )
    }
}

/// 课程、帖子和文章详情页共用的系统分享按钮。
public struct AppDetailShareLink: View {
    public init(item: URL, subject: String, accessibilityLabel: String) {
        self.item = item
        self.subject = subject
        self.accessibilityLabel = accessibilityLabel
    }

    let item: URL
    let subject: String
    let accessibilityLabel: String

    public var body: some View {
        ShareLink(item: item, subject: Text(subject)) {
            Label(accessibilityLabel, systemImage: "square.and.arrow.up")
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("detail.share")
    }
}

/// 帖子、文章和课程详情页共用的圆形评论/点赞按钮。
public struct AppDetailCircleButton<Label: View>: View {
    let action: () -> Void
    let accessibilityLabel: String
    private let label: Label

    public init(
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) {
        self.action = action
        self.accessibilityLabel = accessibilityLabel
        self.label = label()
    }

    public var body: some View {
        Button(action: action) {
            label
                .frame(
                    width: AppDesignSystem.Size.Control.detailActionButton,
                    height: AppDesignSystem.Size.Control.detailActionButton
                )
                .background(AppDesignSystem.Palette.Accent.surface, in: Circle())
                .frame(
                    width: AppDesignSystem.Size.Control.touchTarget,
                    height: AppDesignSystem.Size.Control.touchTarget
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("ui.app-detail-circle-button.action")
    }
}

/// 右下角圆形操作按钮的公共主体，统一尺寸、背景和图标排布。
public struct AppFloatingActionButton: View {
    let systemImage: String
    let badgeText: String?
    let accessibilityLabel: String
    let action: () -> Void
    let accessibilityIdentifier: String?
    @Environment(\.appUsesNativeToolbarActions) private var usesNativeToolbar
    @State private var feedbackToken = 0

    public init(
        systemImage: String,
        badgeText: String? = nil,
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.badgeText = badgeText
        self.accessibilityLabel = accessibilityLabel
        self.action = action
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    public var body: some View {
        Button(action: performAction) {
            if usesNativeToolbar {
                Label(accessibilityLabel, systemImage: systemImage)
                    .labelStyle(.iconOnly)
            } else {
                floatingButtonContent
            }
        }
        .buttonStyle(.plain)
        .badge(usesNativeToolbar ? badgeText.map { Text($0) } : nil)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(badgeText.map { "\($0) 条未读" } ?? "")
        .accessibilityIdentifier(
            accessibilityIdentifier ?? "ui.app-floating-action-button.action"
        )
        .appImpactFeedback(trigger: feedbackToken)
    }

    @ViewBuilder
    private var floatingButtonContent: some View {
        ZStack(alignment: .topTrailing) {
            AppFloatingActionButtonLabel(systemImage: systemImage)

            if let badgeText {
                Text(badgeText)
                    .font(AppDesignSystem.Typography.captionEmphasis)
                    .foregroundStyle(AppDesignSystem.Palette.Highlight.foreground)
                    .padding(.horizontal, AppDesignSystem.Spacing.tiny)
                    .frame(
                        minWidth: AppDesignSystem.Size.FloatingAction.badgeMinimum,
                        minHeight: AppDesignSystem.Size.FloatingAction.badgeMinimum
                    )
                    .background(
                        AppDesignSystem.Palette.Status.danger, in: Capsule()
                    )
                    .offset(
                        x: AppDesignSystem.Spacing.tiny,
                        y: -AppDesignSystem.Spacing.tiny)
            }
        }
    }

    private func performAction() {
        feedbackToken &+= 1
        action()
    }

}

/// 菜单标签复用圆形操作按钮主体，`Button` 和 `Menu` 保持相同的尺寸。
public struct AppFloatingActionButtonLabel: View {
    public init(systemImage: String) {
        self.systemImage = systemImage
    }

    let systemImage: String

    public var body: some View {
        AppFloatingActionButtonSurface {
            Image(systemName: systemImage)
                .font(AppDesignSystem.Typography.bodyEmphasis)
                .foregroundStyle(AppDesignSystem.Foreground.primary)
        }
    }
}

/// 圆形按钮的可复用背景容器，支持校区按钮的选中填充色。
public struct AppFloatingActionButtonSurface<Content: View>: View {
    private let fill: Color?
    private let content: Content

    public init(fill: Color? = nil, @ViewBuilder content: () -> Content) {
        self.fill = fill
        self.content = content()
    }

    public var body: some View {
        content
            .frame(
                width: AppDesignSystem.Size.Control.touchTarget,
                height: AppDesignSystem.Size.Control.touchTarget
            )
            .background(fill ?? .clear, in: Circle())
            .background(.ultraThinMaterial, in: Circle())
            .contentShape(Circle())
    }
}

/// 右下角操作按钮组，统一按钮间距和安全区内边距。
public struct AppFloatingActionStack<Content: View>: View {
    @Environment(\.appWindowLayout) private var windowLayout
    private let axis: Axis
    private let content: Content

    public init(axis: Axis = .vertical, @ViewBuilder content: () -> Content) {
        self.axis = axis
        self.content = content()
    }

    public var body: some View {
        let layout =
            axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: AppDesignSystem.Spacing.regular))
            : AnyLayout(
                VStackLayout(alignment: .trailing, spacing: AppDesignSystem.Spacing.regular))
        layout {
            content
        }
        .padding(.trailing, AppDesignSystem.Spacing.regular)
        .padding(
            .bottom,
            windowLayout.isLandscapeWindow
                ? AppDesignSystem.Spacing.none
                : AppDesignSystem.Size.Layout.floatingActionBottomInset)
    }
}

extension View {
    public func appBrowserActions<Actions: View>(
        floatingBottomInset: CGFloat = 0,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        appBrowserFloatingActions(bottomInset: floatingBottomInset, actions: actions)
            .appSideToolbarActions(actions: actions)
    }

    public func appBrowserFloatingActions<Actions: View>(
        bottomInset: CGFloat = 0,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        modifier(
            AppBrowserFloatingActionsModifier(actions: actions(), bottomInset: bottomInset))
    }

    public func appSideToolbarActions<Actions: View>(@ViewBuilder actions: () -> Actions)
        -> some View
    {
        modifier(AppSideToolbarActionsModifier(actions: actions()))
    }

    public func appBrowserNavigationBar(isPresented: Bool = true) -> some View {
        modifier(AppBrowserNavigationBarModifier(isPresented: isPresented))
    }
}

private struct AppBrowserNavigationBarModifier: ViewModifier {
    let isPresented: Bool
    @Environment(\.appWindowLayout) private var layout
    func body(content: Content) -> some View {
        content.background(AppDesignSystem.Palette.Background.grouped)
            .toolbar(
                isPresented && (layout.usesTopTabBar || layout.usesSideToolbar)
                    ? .visible : .hidden,
                for: .navigationBar
            )
            .appNativeNavigationBarBackground(isPresented: layout.usesOpaqueNavigation)
    }
}

private struct AppBrowserFloatingActionsModifier<Actions: View>: ViewModifier {
    @Environment(\.appWindowLayout) private var layout
    @Environment(\.appPageIsVisible) private var isVisible
    let actions: Actions
    let bottomInset: CGFloat
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if isVisible && !layout.usesSideToolbar {
                AppFloatingActionStack { actions }.padding(.bottom, bottomInset)
            }
        }
    }
}

private struct AppSideToolbarActionsModifier<Actions: View>: ViewModifier {
    @Environment(\.appWindowLayout) private var layout
    @Environment(\.appPageIsVisible) private var isVisible
    let actions: Actions
    func body(content: Content) -> some View {
        content.toolbar {
            #if !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *), layout.usesSideToolbar && isVisible {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    actions.environment(\.appUsesNativeToolbarActions, true)
                }
                .axisBehavior(.verticalPreferred)
            }
            #endif
        }
    }
}

private struct AppInteractiveLabeledContentStyle: LabeledContentStyle {
    let isDestructive: Bool
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            configuration.content.foregroundStyle(.tint)
        } label: {
            configuration.label.foregroundStyle(
                isDestructive
                    ? AnyShapeStyle(AppDesignSystem.Palette.Status.danger)
                    : AnyShapeStyle(AppDesignSystem.Foreground.primary))
        }
        .labeledContentStyle(.automatic)
    }
}

private struct AppSelectableRowBackground: View {
    @Environment(\.appContentColumn) private var column
    let isSelected: Bool
    var color = AppDesignSystem.Palette.Background.secondaryGrouped
    var body: some View {
        ZStack {
            color
            if isSelected && column == .leading { AppSelectionHighlight() }
        }
    }
}

/// 统一所有分组列表的系统样式、section 间距和横向内容边距。
extension View {
    /// 列表标题沿系统主文字色，右侧值沿页面主题，删除动作沿警示色。
    @ViewBuilder public func appInteractiveListRow(
        isDestructive: Bool = false, isSelected: Bool? = nil
    ) -> some View {
        let row = foregroundStyle(
            isDestructive
                ? AnyShapeStyle(AppDesignSystem.Palette.Status.danger)
                : AnyShapeStyle(AppDesignSystem.Foreground.primary)
        )
        .labeledContentStyle(AppInteractiveLabeledContentStyle(isDestructive: isDestructive))
        if let isSelected {
            row.listRowBackground(AppSelectableRowBackground(isSelected: isSelected))
                .focusEffectDisabled()
        } else {
            row.listRowBackground(AppDesignSystem.Palette.Background.secondaryGrouped)
        }
    }

    public func appGroupedListStyle(insetViewport: Bool = false) -> some View {
        modifier(AppGroupedListStyleModifier(insetViewport: insetViewport))
    }
}

private struct AppGroupedListStyleModifier: ViewModifier {
    @Environment(\.appWindowLayout) private var layout
    @Environment(\.appContentColumn) private var column
    let insetViewport: Bool
    func body(content: Content) -> some View {
        let inset = insetViewport || (layout.hasHorizontalSystemInsets && column != .leading)
        content.listStyle(.insetGrouped)
            .listSectionSpacing(AppDesignSystem.Spacing.content)
            .contentMargins(.top, 0, for: .scrollContent)
            .contentMargins(
                .horizontal,
                inset ? AppDesignSystem.Spacing.tiny : AppDesignSystem.Spacing.regular,
                for: .scrollContent
            )
            .padding(
                .horizontal, inset ? AppDesignSystem.Spacing.tiny : AppDesignSystem.Spacing.none
            )
    }
}

extension View {

    public func appGroupedSectionStyle() -> some View {
        listRowBackground(AppDesignSystem.Palette.Background.secondaryGrouped)
    }

    /// 仅收紧列表行上下留白，保持系统默认水平内容边距。
    @ViewBuilder
    public func appListRowInsets() -> some View {
        if #available(iOS 26.0, macOS 26.0, watchOS 26.0, *) {
            listRowInsets(.vertical, AppDesignSystem.Spacing.tiny)
        } else {
            listRowInsets(
                EdgeInsets(
                    top: AppDesignSystem.Spacing.tiny,
                    leading: AppDesignSystem.Spacing.section,
                    bottom: AppDesignSystem.Spacing.tiny,
                    trailing: AppDesignSystem.Spacing.section
                ))
        }
    }

    public func appCommentSectionStyle() -> some View {
        background(
            AppDesignSystem.Palette.Background.system,
            in: AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped)
        )
        .overlay {
            AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped)
                .stroke(AppDesignSystem.Palette.Border.subtle, lineWidth: 1)
        }
    }

    public func appFeedCardStyle() -> some View {
        modifier(AppFeedCardStyleModifier())
    }
}

private struct AppFeedCardStyleModifier: ViewModifier {
    @Environment(\.appFeedRowIsSelected) private var isSelected
    func body(content: Content) -> some View {
        content.padding(AppDesignSystem.Spacing.content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                AppSelectableRowBackground(isSelected: isSelected, color: .clear)
            )
            .contentShape(Rectangle())
    }
}
#endif
