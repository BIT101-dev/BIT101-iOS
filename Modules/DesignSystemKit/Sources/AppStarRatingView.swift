#if os(iOS)
import SwiftUI

/// 共享 5 星打分组件；支持 0...10 半星刻度展示，也支持 1...5 整星直接点选。
public struct AppStarRatingRow: View {
    private let rating: Int
    private let supportsHalfStars: Bool
    private let tint: Color
    private let onSelectStar: ((Int) -> Void)?

    public init(
        rating: Int,
        supportsHalfStars: Bool = false,
        tint: Color = AppDesignSystem.Course.accent,
        onSelectStar: ((Int) -> Void)? = nil
    ) {
        self.rating = rating
        self.supportsHalfStars = supportsHalfStars
        self.tint = tint
        self.onSelectStar = onSelectStar
    }

    public var body: some View {
        HStack(spacing: AppDesignSystem.Spacing.tiny) {
            ForEach(1...5, id: \.self) { star in
                if let onSelectStar {
                    Button {
                        onSelectStar(star)
                    } label: {
                        starImage(for: star)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(star) 星")
                    .accessibilityAddTraits(isSelected(star) ? .isSelected : [])
                } else {
                    starImage(for: star)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private func starImage(for star: Int) -> some View {
        Image(systemName: symbol(for: star))
            .font(AppDesignSystem.Typography.title)
            .foregroundStyle(tint)
    }

    private func isSelected(_ star: Int) -> Bool {
        supportsHalfStars ? rating == star * 2 : rating == star
    }

    private func symbol(for star: Int) -> String {
        if supportsHalfStars {
            let fullStarThreshold = star * 2
            if rating >= fullStarThreshold {
                return "star.fill"
            }
            if rating == fullStarThreshold - 1 {
                return "star.leadinghalf.filled"
            }
            return "star"
        }
        return rating >= star ? "star.fill" : "star"
    }
}
#endif
