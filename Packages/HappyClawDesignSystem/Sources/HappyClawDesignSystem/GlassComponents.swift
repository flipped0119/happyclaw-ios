import SwiftUI
import HappyClawCore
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
    let maxLines: Int

    public init(_ text: String, tone: HCStatusTone = .neutral, showDot: Bool = false, maxLines: Int = 1) {
        self.text = text
        self.tone = tone
        self.showDot = showDot
        self.maxLines = max(1, maxLines)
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
        let allowsWrapping = maxLines > 1
        HStack(alignment: allowsWrapping ? .firstTextBaseline : .center, spacing: 5) {
            if showDot {
                Circle()
                    .fill(tintColor)
                    .frame(width: 6, height: 6)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(maxLines)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
        }
        .fixedSize(horizontal: !allowsWrapping, vertical: allowsWrapping)
        .foregroundStyle(tintColor)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background {
            if allowsWrapping {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tintColor.opacity(palette.isDark ? 0.18 : 0.11))
            } else {
                Capsule().fill(tintColor.opacity(palette.isDark ? 0.18 : 0.11))
            }
        }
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

// MARK: - Brand Logo Badge (Official HappyClaw Logo + Curated Assistant Icon Presets)

public struct HCBrandMark: View {
    @Environment(\.hcPalette) private var palette
    let size: CGFloat
    let styleOverride: HCAssistantIconStyle?

    public init(size: CGFloat = 36, styleOverride: HCAssistantIconStyle? = nil) {
        self.size = size
        self.styleOverride = styleOverride
    }

    private var activeStyle: HCAssistantIconStyle {
        styleOverride ?? palette.assistantIconStyle
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            switch activeStyle {
            case .classic:
                classicArtwork
            case .baby:
                babyMascotArtwork
            case .hermes:
                hermesDualRingArtwork
            case .persona:
                personaLiquidOrbArtwork
            case .terminal:
                terminalGeekArtwork
            case .paw:
                luckyPawArtwork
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
        .accessibilityLabel("HappyClaw · \(activeStyle.displayName)")
    }

    @ViewBuilder
    private var classicArtwork: some View {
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

    /// Cute pure-vector "奶娃" (chubby baby) mascot with soft milk-peach backdrop,
    /// ahoge hair curl, glossy sparkling eyes, rosy cheeks, and sweet smile.
    private var babyMascotArtwork: some View {
        ZStack {
            LinearGradient(
                colors: palette.isDark
                    ? [Color(red: 0.28, green: 0.21, blue: 0.25), Color(red: 0.18, green: 0.14, blue: 0.19)]
                    : [Color(red: 1.0, green: 0.95, blue: 0.92), Color(red: 1.0, green: 0.87, blue: 0.85)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Cute top ahoge curl (呆毛)
            Path { path in
                let cx = size * 0.5
                path.move(to: CGPoint(x: cx, y: size * 0.21))
                path.addQuadCurve(
                    to: CGPoint(x: cx + size * 0.13, y: size * 0.11),
                    control: CGPoint(x: cx - size * 0.06, y: size * 0.08)
                )
            }
            .stroke(
                Color(red: 0.34, green: 0.23, blue: 0.19),
                style: StrokeStyle(lineWidth: max(1.4, size * 0.055), lineCap: .round)
            )

            // Soft chubby baby head
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.94, blue: 0.88), Color(red: 1.0, green: 0.88, blue: 0.80)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: size * 0.66, height: size * 0.64)
                .offset(y: size * 0.05)

            // Gentle bangs cap
            Ellipse()
                .fill(Color(red: 0.34, green: 0.23, blue: 0.19))
                .frame(width: size * 0.44, height: size * 0.16)
                .offset(y: -size * 0.20)

            // Rosy cheeks
            HStack(spacing: size * 0.30) {
                Circle()
                    .fill(Color(red: 1.0, green: 0.56, blue: 0.62).opacity(0.55))
                    .frame(width: size * 0.13, height: size * 0.10)
                Circle()
                    .fill(Color(red: 1.0, green: 0.56, blue: 0.62).opacity(0.55))
                    .frame(width: size * 0.13, height: size * 0.10)
            }
            .offset(y: size * 0.11)

            // Sparkling eyes
            HStack(spacing: size * 0.18) {
                babyEye
                babyEye
            }
            .offset(y: size * 0.03)

            // Sweet little smile
            Path { path in
                let cx = size * 0.5
                let y = size * 0.64
                path.move(to: CGPoint(x: cx - size * 0.075, y: y))
                path.addQuadCurve(
                    to: CGPoint(x: cx + size * 0.075, y: y),
                    control: CGPoint(x: cx, y: y + size * 0.075)
                )
            }
            .stroke(
                Color(red: 0.45, green: 0.25, blue: 0.22),
                style: StrokeStyle(lineWidth: max(1.2, size * 0.045), lineCap: .round)
            )
        }
    }

    private var babyEye: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(Color(red: 0.20, green: 0.14, blue: 0.13))
                .frame(width: size * 0.105, height: size * 0.115)
            Circle()
                .fill(.white)
                .frame(width: size * 0.038, height: size * 0.038)
                .offset(x: size * 0.018, y: size * 0.018)
        }
    }

    /// Hermes-inspired precision dual orbital rings & crisp center star.
    private var hermesDualRingArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [
                    palette.brandAccent.opacity(palette.isDark ? 0.30 : 0.16),
                    palette.surface
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Ellipse()
                .strokeBorder(palette.brandAccent.opacity(0.85), lineWidth: max(1.2, size * 0.045))
                .frame(width: size * 0.72, height: size * 0.38)
                .rotationEffect(.degrees(-28))
            Ellipse()
                .strokeBorder(palette.brandAccent.opacity(0.45), lineWidth: max(1.0, size * 0.038))
                .frame(width: size * 0.72, height: size * 0.38)
                .rotationEffect(.degrees(28))
            Image(systemName: "sparkle")
                .font(.system(size: size * 0.34, weight: .bold))
                .foregroundStyle(palette.brandAccent)
        }
    }

    /// Persona-inspired luminous liquid orb with specular glass highlight.
    private var personaLiquidOrbArtwork: some View {
        ZStack {
            RadialGradient(
                colors: [
                    palette.brandAccent.opacity(0.95),
                    palette.brandAccent.opacity(0.45),
                    palette.isDark ? Color(red: 0.06, green: 0.08, blue: 0.16) : Color(red: 0.92, green: 0.95, blue: 1.0)
                ],
                center: .topLeading,
                startRadius: size * 0.05,
                endRadius: size * 0.85
            )
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.white.opacity(0.75), .white.opacity(0.0)],
                        center: .center,
                        startRadius: 0,
                        endRadius: size * 0.32
                    )
                )
                .frame(width: size * 0.56, height: size * 0.56)
                .offset(x: -size * 0.14, y: -size * 0.16)
            Circle()
                .strokeBorder(.white.opacity(0.35), lineWidth: max(0.8, size * 0.025))
                .padding(size * 0.12)
        }
    }

    /// Minimalist developer terminal glyph with theme accent prompt.
    private var terminalGeekArtwork: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.11, blue: 0.14), Color(red: 0.04, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            HStack(spacing: size * 0.04) {
                Text(">_")
                    .font(.system(size: size * 0.40, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.brandAccent)
            }
        }
    }

    /// Warm vector lucky cat paw preset.
    private var luckyPawArtwork: some View {
        ZStack {
            LinearGradient(
                colors: palette.isDark
                    ? [Color(red: 0.25, green: 0.19, blue: 0.15), Color(red: 0.15, green: 0.12, blue: 0.10)]
                    : [Color(red: 1.0, green: 0.96, blue: 0.88), Color(red: 0.99, green: 0.89, blue: 0.78)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "pawprint.fill")
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(palette.brandAccent)
        }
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
