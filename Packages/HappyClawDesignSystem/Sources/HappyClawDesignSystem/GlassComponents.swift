import SwiftUI
import HappyClawDesignTokens
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Status Badge

public enum HCStatusTone: Sendable {
    case accent
    case success
    case warning
    case danger
    case neutral
}

public struct HCStatusBadge: View {
    @Environment(\.hcPalette) private var palette
    let text: String
    let tone: HCStatusTone
    let showDot: Bool
    let allowsTruncation: Bool

    public init(_ text: String, tone: HCStatusTone = .neutral, showDot: Bool = false, allowsTruncation: Bool = false) {
        self.text = text
        self.tone = tone
        self.showDot = showDot
        self.allowsTruncation = allowsTruncation
    }

    private var tintColor: Color {
        switch tone {
        case .accent: return palette.accent
        case .success: return palette.success
        case .warning: return palette.warning
        case .danger: return palette.danger
        case .neutral: return palette.textSecondary
        }
    }

    public var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle()
                    .fill(tintColor)
                    .frame(width: 6, height: 6)
                    .fixedSize()
            }
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .fixedSize(horizontal: !allowsTruncation, vertical: true)
        .foregroundStyle(tintColor)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(tintColor.opacity(palette.isDark ? 0.18 : 0.11))
        )
    }
}

// MARK: - Floating Liquid Glass Circle Icon Button

public struct HCGlassCircleButton: View {
    @Environment(\.hcPalette) private var palette
    let systemImage: String
    let accessibilityLabel: String
    let tint: Color?
    let action: () -> Void

    public init(
        systemImage: String,
        accessibilityLabel: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel
        self.tint = tint
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .hcScaledFont(size: 16, weight: .semibold)
                .foregroundStyle(tint ?? palette.textPrimary)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hcLiquidGlass(in: Circle(), interactive: true)
        .accessibilityLabel(accessibilityLabel)
    }
}

// MARK: - Metric Tile

public struct HCMetricTile: View {
    @Environment(\.hcPalette) private var palette
    let title: String
    let value: String
    let subtitle: String?
    let icon: String

    public init(title: String, value: String, subtitle: String? = nil, icon: String) {
        self.title = title
        self.value = value
        self.subtitle = subtitle
        self.icon = icon
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                Spacer(minLength: 4)
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(HappyClawMetrics.cardPadding)
        .hcPaperCard()
    }
}

// MARK: - Section Header

public struct HCSectionHeader: View {
    @Environment(\.hcPalette) private var palette
    let title: String
    let trailing: String?

    public init(_ title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - Empty State

public struct HCEmptyStateView: View {
    @Environment(\.hcPalette) private var palette
    let icon: String
    let title: String
    let subtitle: String
    let actionTitle: String?
    let action: (() -> Void)?

    public init(
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .hcScaledFont(size: 32, weight: .medium)
                .foregroundStyle(palette.accent)
                .frame(width: 60, height: 60)
                .background(Circle().fill(palette.accentSoft))
            Text(title)
                .font(.headline)
                .foregroundStyle(palette.textPrimary)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.onAccent)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(palette.accent))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Brand Logo Badge (Official HappyClaw Logo)

public struct HCBrandMark: View {
    @Environment(\.hcPalette) private var palette
    let size: CGFloat

    public init(size: CGFloat = 36) {
        self.size = size
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        Group {
            if let image = Self.officialLogoImage {
                image
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color(red: 1.0, green: 249.0 / 255.0, blue: 224.0 / 255.0)
                    Image(systemName: "terminal.fill")
                        .font(.system(size: size * 0.48, weight: .bold))
                        .foregroundStyle(Color(red: 245.0 / 255.0, green: 127.0 / 255.0, blue: 40.0 / 255.0))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                palette.brandAccentPreset == .themeDefault
                    ? (palette.isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
                    : palette.brandAccent.opacity(0.75),
                lineWidth: palette.brandAccentPreset == .themeDefault ? max(0.5, size * 0.015) : max(1.2, size * 0.04)
            )
        )
        .shadow(
            color: (palette.brandAccentPreset == .themeDefault ? Color.black : palette.brandAccent)
                .opacity(palette.isDark ? 0.30 : 0.14),
            radius: max(3, size * 0.14),
            y: max(1, size * 0.05)
        )
        .accessibilityLabel("HappyClaw")
    }

    private static let officialLogoImage: Image? = {
        guard let url = Bundle.module.url(forResource: "HappyClawLogo", withExtension: "png") else {
            return nil
        }
        #if canImport(UIKit)
        guard let uiImage = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: uiImage)
        #elseif canImport(AppKit)
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }()
}

// MARK: - Live Breathing Agent Orb (Inspired by Hermex BotFaceMotion)

/// Isolated breathing halo behind `HCBrandMark` while the agent is actively thinking/streaming.
/// Uses a strictly scoped `PhaseAnimator` with `.transaction { $0.animation = nil }` on its container
/// so the pulse NEVER leaks implicit `.repeatForever` animation transactions into enclosing
/// `LazyVStack` / `ScrollView` chat layouts (which caused periodic chat viewport jumping).
public struct HCLiveAgentOrb: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let size: CGFloat
    public let isActive: Bool

    public init(size: CGFloat = 24, isActive: Bool = true) {
        self.size = size
        self.isActive = isActive
    }

    public var body: some View {
        ZStack {
            if isActive && !reduceMotion {
                PhaseAnimator([false, true]) { expanded in
                    Circle()
                        .fill(palette.brandAccent.opacity(expanded ? 0.28 : 0.12))
                        .frame(width: size + 8, height: size + 8)
                        .scaleEffect(expanded ? 1.07 : 0.94)
                } animation: { _ in
                    .easeInOut(duration: 1.25)
                }
            }
            HCBrandMark(size: size)
        }
        .frame(width: size + 8, height: size + 8)
        .transaction { $0.animation = nil }
    }
}

// MARK: - Compact Relative Time Formatter (Inspired by Hermex SessionRowView)

public enum HCRelativeTimeFormatter {
    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func string(from isoString: String?, now: Date = Date()) -> String? {
        guard let isoString, !isoString.isEmpty else { return nil }
        guard let date = (try? isoFractional.parse(isoString)) ?? (try? isoPlain.parse(isoString)) else {
            return nil
        }
        let diff = now.timeIntervalSince(date)
        if diff < 60 { return "刚刚" }
        if diff < 3600 { return "\(Int(diff / 60))分钟前" }
        if diff < 86_400 { return "\(Int(diff / 3600))小时前" }
        let cal = Calendar.current
        if cal.isDateInYesterday(date) { return "昨天" }
        let comps = cal.dateComponents([.month, .day], from: date)
        if let m = comps.month, let d = comps.day {
            return String(format: "%02d/%02d", m, d)
        }
        return nil
    }
}
