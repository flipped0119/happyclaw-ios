import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Flagship iOS 26 Liquid Glass bottom-sheet model selector with 1:1 parity to HappyClaw Web `ModelSelector.tsx`.
/// Preserves connection groups (`official` / `third_party` / `codex`), default inheritance source,
/// relay pass-through rows ("由中转站决定"), context window badges, usable/reauth status,
/// search + connection filter chips, and reasoning effort switching — rendered with refractive glass depth
/// and full non-truncated model visibility.
struct ModelPickerSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var selectedConnectionFilterId: String?

    private var selection: SessionModelSelectionState? {
        store.activeModelSelection
    }

    private var connections: [ModelConnectionOption] {
        if let selection, !selection.connections.isEmpty {
            return selection.connections
        }
        let grouped = Dictionary(grouping: store.activeModelOptions) { option in
            option.modelConfigId ?? option.provider ?? "default"
        }
        return grouped.keys.sorted().compactMap { key in
            guard let items = grouped[key], let first = items.first else { return nil }
            return ModelConnectionOption(
                id: key,
                name: first.provider ?? "默认连接",
                kind: first.connectionKind,
                defaultModel: first.model,
                usable: first.usable,
                needsReauth: first.needsReauth,
                models: items
            )
        }
    }

    private var filteredConnections: [ModelConnectionOption] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return connections.compactMap { connection in
            if let filterId = selectedConnectionFilterId, connection.id != filterId {
                return nil
            }
            guard !query.isEmpty else { return connection }
            let connectionMatches = connection.name.lowercased().contains(query)
                || connection.kind.badgeTitle.lowercased().contains(query)
                || connection.kind.rawValue.lowercased().contains(query)
            if connectionMatches {
                return connection
            }
            let matchedModels = connection.models.filter { item in
                item.displayName.lowercased().contains(query)
                    || item.model.lowercased().contains(query)
                    || (item.provider?.lowercased().contains(query) ?? false)
            }
            guard !matchedModels.isEmpty else { return nil }
            return ModelConnectionOption(
                id: connection.id,
                name: connection.name,
                kind: connection.kind,
                defaultModel: connection.defaultModel,
                usable: connection.usable,
                needsReauth: connection.needsReauth,
                models: matchedModels
            )
        }
    }

    private var totalModelCount: Int {
        connections.reduce(0) { $0 + $1.models.count }
    }

    private var activeSummarySubtitle: String {
        if let selection {
            let modelTitle = selection.triggerLabel
            if let connName = selection.activeConnection?.name, !connName.isEmpty {
                return "\(connName) · \(modelTitle)"
            }
            return modelTitle
        }
        return store.activeModelSummary.model.isEmpty ? "默认模型" : store.activeModelSummary.model
    }

    var body: some View {
        ZStack {
            ambientGlassBackdrop

            VStack(spacing: 0) {
                floatingGlassHeader
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        glassSearchField

                        if let selection, !selection.availableEfforts.isEmpty {
                            effortGlassDock(selection: selection)
                        }

                        if connections.count > 1 {
                            connectionFilterBar
                        }

                        if let selection,
                           searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           selectedConnectionFilterId == nil {
                            defaultModelGlassCard(selection: selection)
                        }

                        if filteredConnections.isEmpty {
                            emptyGlassState
                        } else {
                            ForEach(filteredConnections) { connection in
                                connectionGlassCard(connection)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                }
                .hcSoftScrollEdge()
            }
        }
    }

    // MARK: - Ambient Liquid Glass Backdrop

    private var ambientGlassBackdrop: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            // Subtle warm atmospheric tint so the glass panel harmonizes with HappyClaw's palette
            LinearGradient(
                colors: [
                    palette.canvas.opacity(palette.isDark ? 0.56 : 0.62),
                    palette.canvas.opacity(palette.isDark ? 0.72 : 0.78),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Refractive upper-leading terracotta bloom
            RadialGradient(
                colors: [
                    palette.accent.opacity(palette.isDark ? 0.22 : 0.14),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.12, y: 0.04),
                startRadius: 12,
                endRadius: 280
            )
            .ignoresSafeArea()

            // Delicate opposing cool ambient shimmer
            RadialGradient(
                colors: [
                    Color.blue.opacity(palette.isDark ? 0.12 : 0.06),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.92, y: 0.78),
                startRadius: 16,
                endRadius: 260
            )
            .ignoresSafeArea()
        }
    }

    // MARK: - Floating Glass Header

    private var floatingGlassHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                palette.accent.opacity(palette.isDark ? 0.34 : 0.22),
                                palette.accent.opacity(palette.isDark ? 0.14 : 0.08),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(palette.isDark ? 0.38 : 0.8),
                                        palette.accent.opacity(0.3),
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.9
                            )
                    )
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accent)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("选择模型")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    if totalModelCount > 0 {
                        Text("\(totalModelCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(palette.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.05))
                            )
                    }
                }
                Text(activeSummarySubtitle)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hcLiquidGlass(in: Circle(), interactive: true)
            .accessibilityLabel("关闭模型选择")
        }
    }

    // MARK: - Search & Connection Filter Chips

    private var glassSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.textMuted)
            TextField("搜索连接或模型名称…", text: $searchText)
                .font(.subheadline)
                .foregroundStyle(palette.textPrimary)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        searchText = ""
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(palette.textMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .hcLiquidGlass(in: Capsule(), interactive: false)
    }

    private var connectionFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HCGlassEffectGroup(spacing: 8) {
                HStack(spacing: 8) {
                    filterGlassChip(
                        title: "全部",
                        dotColor: palette.accent,
                        isActive: selectedConnectionFilterId == nil
                    ) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            selectedConnectionFilterId = nil
                        }
                    }

                    ForEach(connections) { conn in
                        filterGlassChip(
                            title: conn.name,
                            dotColor: vendorColor(for: conn.kind),
                            isActive: selectedConnectionFilterId == conn.id
                        ) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                selectedConnectionFilterId = (selectedConnectionFilterId == conn.id) ? nil : conn.id
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 1)
            }
        }
    }

    private func filterGlassChip(
        title: String,
        dotColor: Color,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isActive ? palette.accent : dotColor.opacity(0.85))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption.weight(isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? palette.accent : palette.textPrimary.opacity(0.85))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .hcLiquidGlass(in: Capsule(), interactive: true, tinted: isActive)
    }

    // MARK: - Reasoning Effort Glass Dock

    private func effortGlassDock(selection: SessionModelSelectionState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "brain.head.profile")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text("推理强度")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                if let eff = selection.effectiveEffort {
                    Text(ModelEffortLabels.display(for: eff))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(palette.accent.opacity(palette.isDark ? 0.2 : 0.12)))
                }
            }

            HStack(spacing: 6) {
                ForEach(selection.availableEfforts, id: \.self) { effort in
                    effortChipButton(
                        effort: effort,
                        isSelected: selection.effectiveEffort == effort
                    )
                }
            }
        }
        .padding(13)
        .modifier(ModelGlassPanelModifier(cornerRadius: 18, highlighted: false))
    }

    private func effortChipButton(effort: String, isSelected: Bool) -> some View {
        let gradientColors: [Color] = isSelected
            ? [palette.accent, palette.accent.opacity(0.86)]
            : [
                palette.isDark ? Color.white.opacity(0.07) : Color.white.opacity(0.55),
                palette.isDark ? Color.white.opacity(0.04) : Color.white.opacity(0.32),
            ]
        let strokeColor: Color = isSelected
            ? Color.white.opacity(0.28)
            : (palette.isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.8))

        return Button {
            Task { @MainActor in
                await store.selectEffort(effort)
            }
        } label: {
            Text(ModelEffortLabels.display(for: effort))
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: gradientColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            Capsule().strokeBorder(strokeColor, lineWidth: 0.75)
                        )
                        .shadow(
                            color: isSelected ? palette.accent.opacity(0.32) : Color.clear,
                            radius: 6,
                            y: 2
                        )
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Default Inheritance Hero Glass Card

    private func defaultModelGlassCard(selection: SessionModelSelectionState) -> some View {
        let isDefaultActive = !selection.isCustomSelection
        return Button {
            Task {
                await store.resetModelToDefault()
                dismiss()
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            selection.defaultConnectionMissing
                                ? palette.warning.opacity(palette.isDark ? 0.24 : 0.16)
                                : palette.accent.opacity(palette.isDark ? 0.24 : 0.15)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(
                                    (selection.defaultConnectionMissing ? palette.warning : palette.accent).opacity(0.35),
                                    lineWidth: 0.75
                                )
                        )
                    Image(systemName: selection.defaultConnectionMissing ? "exclamationmark.triangle.fill" : "wand.and.stars")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.accent)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(selection.defaultSource.displayLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        HCStatusBadge("默认", tone: isDefaultActive ? .accent : .neutral)
                    }
                    Text(selection.defaultDescription)
                        .font(.caption)
                        .foregroundStyle(selection.defaultConnectionMissing ? palette.warning : palette.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                if isDefaultActive {
                    selectedCheckmarkBadge
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 12)
            .modifier(ModelGlassPanelModifier(cornerRadius: 18, highlighted: isDefaultActive))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Connection Glass Group Card

    private func connectionGlassCard(_ connection: ModelConnectionOption) -> some View {
        let accentTint = vendorColor(for: connection.kind)
        return VStack(alignment: .leading, spacing: 0) {
            // Connection Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(accentTint.opacity(palette.isDark ? 0.22 : 0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(accentTint.opacity(0.32), lineWidth: 0.7)
                        )
                    Image(systemName: vendorIcon(for: connection.kind))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accentTint)
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(connection.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        HCStatusBadge(connection.kind.badgeTitle, tone: badgeTone(for: connection.kind))
                        if connection.needsReauth {
                            HCStatusBadge("需重新登录", tone: .warning)
                        } else if !connection.usable {
                            HCStatusBadge("缺少凭据", tone: .danger)
                        }
                    }
                }

                Spacer(minLength: 6)

                Text("\(connection.models.count) 项")
                    .font(.caption2.weight(.medium).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.04))
                    )
            }
            .padding(.horizontal, 13)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Inset Model Rows inside the unified Glass Group Container
            VStack(spacing: 6) {
                ForEach(connection.models) { option in
                    modelGlassRow(option)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .modifier(ModelGlassPanelModifier(cornerRadius: 20, highlighted: false))
    }

    private func modelGlassRow(_ option: ModelOptionItem) -> some View {
        let isSelected = selection?.isSelected(option: option) ?? false
        let showTechnicalId = !option.isRelayPassthrough
            && option.displayName.caseInsensitiveCompare(option.model) != .orderedSame

        return Button {
            guard option.usable else { return }
            Task {
                await store.selectModel(option)
                dismiss()
            }
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    // Full non-truncated model name (wraps cleanly up to 2 lines)
                    Text(option.displayName)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(option.usable ? palette.textPrimary : palette.textMuted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    // Metadata line: technical ID / relay hint + context window + effort indicator
                    HStack(spacing: 6) {
                        if option.isRelayPassthrough {
                            Text("由中转站服务端决定实际模型")
                                .font(.caption2)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(1)
                        } else if showTechnicalId {
                            Text(option.model)
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let window = option.formattedContextWindow {
                            Text(window)
                                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(palette.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.055))
                                )
                        }

                        if !option.efforts.isEmpty {
                            HStack(spacing: 2) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("可调推理")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .foregroundStyle(palette.textMuted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                            )
                        }
                    }
                }

                Spacer(minLength: 6)

                if isSelected {
                    selectedCheckmarkBadge
                } else if option.usable {
                    Circle()
                        .strokeBorder(
                            palette.isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.14),
                            lineWidth: 1.1
                        )
                        .frame(width: 20, height: 20)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(
                        isSelected
                            ? palette.accent.opacity(palette.isDark ? 0.22 : 0.13)
                            : (palette.isDark ? Color.white.opacity(0.045) : Color.white.opacity(0.48))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isSelected
                                    ? LinearGradient(
                                        colors: [
                                            palette.accent.opacity(0.72),
                                            palette.accent.opacity(0.32),
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                    : LinearGradient(
                                        colors: [
                                            Color.white.opacity(palette.isDark ? 0.12 : 0.72),
                                            palette.border.opacity(palette.isDark ? 0.25 : 0.38),
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                lineWidth: isSelected ? 1.1 : 0.65
                            )
                    )
            )
            .opacity(option.usable ? 1.0 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!option.usable)
    }

    private var selectedCheckmarkBadge: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 20, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(palette.onAccent, palette.accent)
            .shadow(color: palette.accent.opacity(0.35), radius: 5, y: 1)
    }

    private var emptyGlassState: some View {
        VStack(spacing: 10) {
            Image(systemName: "cpu")
                .font(.title2)
                .foregroundStyle(palette.textMuted)
            Text(connections.isEmpty ? "当前工作区尚未配置可用模型连接" : "没有匹配的模型")
                .font(.subheadline)
                .foregroundStyle(palette.textMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .modifier(ModelGlassPanelModifier(cornerRadius: 20, highlighted: false))
    }

    // MARK: - Vendor Semantics

    private func badgeTone(for kind: ModelConnectionKind) -> HCStatusTone {
        switch kind {
        case .official: return .accent
        case .thirdParty: return .neutral
        case .codex: return .success
        }
    }

    private func vendorColor(for kind: ModelConnectionKind) -> Color {
        switch kind {
        case .official: return palette.accent
        case .thirdParty: return Color(red: 0.34, green: 0.52, blue: 0.94)
        case .codex: return palette.success
        }
    }

    private func vendorIcon(for kind: ModelConnectionKind) -> String {
        switch kind {
        case .official: return "sparkles"
        case .thirdParty: return "network"
        case .codex: return "cpu"
        }
    }
}

/// Frosted Liquid Glass card surface with top-leading specular rim highlight for model selector containers.
private struct ModelGlassPanelModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let cornerRadius: CGFloat
    let highlighted: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(
                shape
                    .fill(.thinMaterial)
                    .overlay(
                        shape.fill(
                            highlighted
                                ? palette.accent.opacity(palette.isDark ? 0.16 : 0.10)
                                : (palette.isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.55))
                        )
                    )
                    .overlay(
                        shape.strokeBorder(
                            LinearGradient(
                                colors: highlighted
                                    ? [
                                        palette.accent.opacity(0.75),
                                        Color.white.opacity(palette.isDark ? 0.22 : 0.8),
                                        palette.accent.opacity(0.32),
                                    ]
                                    : [
                                        Color.white.opacity(palette.isDark ? 0.26 : 0.88),
                                        palette.border.opacity(palette.isDark ? 0.45 : 0.45),
                                    ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: highlighted ? 1.15 : 0.85
                        )
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.28 : 0.06),
                        radius: 14,
                        y: 5
                    )
            )
    }
}

enum ModelEffortLabels {
    static func display(for raw: String) -> String {
        switch raw.lowercased() {
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "超高"
        case "max": return "极致"
        default: return raw
        }
    }
}
