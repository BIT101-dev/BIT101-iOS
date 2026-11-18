#if os(iOS)
import SwiftUI

public struct AppSelectionHighlight: View {
    public init() {}
    public var body: some View {
        Rectangle().fill(.tint.opacity(AppDesignSystem.Opacity.selection)).allowsHitTesting(
            false)
    }
}

/// AppFeedRow 为信息流提供零间距行容器，并为非末行显示缩进分割线。
public struct AppFeedRow<Content: View>: View {
    @Environment(\.appContentColumn) private var column
    let isLast: Bool
    let isSelected: Bool
    private let content: Content

    public init(isLast: Bool, isSelected: Bool = false, @ViewBuilder content: () -> Content) {
        self.isLast = isLast
        self.isSelected = isSelected
        self.content = content()
    }

    public var body: some View {
        VStack(spacing: AppDesignSystem.Spacing.none) {
            content

            if !isLast {
                Divider()
                    .padding(.leading, AppDesignSystem.Spacing.content)
                    .accessibilityHidden(true)
            }
        }
        .environment(\.appFeedRowIsSelected, isSelected && column == .leading)
    }
}

/// 日程和成绩详情页共用的课程评价入口行。
public struct AppCourseEvaluationRow: View {
    let isLoading: Bool

    public init(isLoading: Bool = false) {
        self.isLoading = isLoading
    }

    public var body: some View {
        HStack(spacing: AppDesignSystem.Spacing.regular) {
            Text("查看课程评价")

            Spacer(minLength: AppDesignSystem.Spacing.none)
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

extension View {
    @ViewBuilder public func appTopScrollEdgeHidden() -> some View {
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder public func appNavigationSurface(hideTopScrollEdge: Bool = false) -> some View {
        let base = background(AppDesignSystem.Palette.Background.grouped)
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            base.containerBackground(AppDesignSystem.Palette.Background.grouped, for: .navigation)
                .scrollEdgeEffectHidden(hideTopScrollEdge, for: .top)
        } else if #available(iOS 18.0, macCatalyst 18.0, *) {
            base.containerBackground(AppDesignSystem.Palette.Background.grouped, for: .navigation)
        } else {
            base
        }
    }
}

#endif
