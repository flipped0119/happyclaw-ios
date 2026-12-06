import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Lightweight slash (`/`) command and `@` workspace-file autocomplete panel shown above
/// `GlassChatComposer` (modeled after Scarf `IOSSlashCommandMenu` & Hermex `ComposerSlashTrigger`, MIT).
enum ComposerAutocompleteTrigger: Equatable {
    case slash(query: String, range: Range<String.Index>)
    case file(query: String, range: Range<String.Index>)

    static func detect(in text: String) -> ComposerAutocompleteTrigger? {
        guard !text.isEmpty else { return nil }
        // Inspect the trailing token after the last whitespace/newline.
        let tokenStart: String.Index
        if let lastBreak = text.lastIndex(where: { $0.isWhitespace || $0.isNewline }) {
            tokenStart = text.index(after: lastBreak)
        } else {
            tokenStart = text.startIndex
        }
        guard tokenStart < text.endIndex else { return nil }
        let token = String(text[tokenStart...])
        let range = tokenStart ..< text.endIndex
        if token.hasPrefix("/") && tokenStart == text.startIndex {
            return .slash(query: String(token.dropFirst()), range: range)
        }
        if token.hasPrefix("@") && !token.hasPrefix("@\"") {
            return .file(query: String(token.dropFirst()), range: range)
        }
        return nil
    }
}

struct ComposerSlashOption: Identifiable, Equatable {
    let id: String
    let command: String
    let title: String
    let subtitle: String
    let systemImage: String
}

struct ComposerAutocompleteChoice: Identifiable {
    let id: String
    let replacement: String
    let title: String
    let subtitle: String
}

struct ComposerAutocompleteOverlay: View {
    @Environment(AppStore.self) private var store
    let trigger: ComposerAutocompleteTrigger
    let selection: Int
    let onApplyReplacement: (String, Range<String.Index>) -> Void

    static func choices(trigger: ComposerAutocompleteTrigger?, store: AppStore) -> [ComposerAutocompleteChoice] {
        guard let trigger else { return [] }
        let query: String
        let all: [ComposerAutocompleteChoice]
        switch trigger {
        case let .slash(q, _):
            query = q
            all = [
                .init(id: "clear", replacement: "/clear", title: "/clear", subtitle: "清空当前会话上下文"),
                .init(id: "fresh", replacement: "/fresh ", title: "/fresh", subtitle: "开启新窗口并携带交接备注")
            ] + store.skills.filter(\.enabled).map {
                .init(id: "skill:" + $0.id, replacement: "/" + $0.name + " ", title: "/" + $0.name, subtitle: $0.description ?? "调用技能")
            }
        case let .file(q, _):
            query = q
            all = store.activeAutocompleteFiles.filter { !$0.isDirectory }.map {
                .init(id: $0.path, replacement: "@\"" + $0.path + "\" ", title: $0.name, subtitle: $0.path)
            }
        }
        if case .slash = trigger, all.contains(where: { $0.title == store.composerText.trimmingCharacters(in: .whitespacesAndNewlines) }) { return [] }
        return Array(all.filter { $0.replacement != store.composerText }.filter { query.isEmpty || ($0.title + " " + $0.subtitle).localizedCaseInsensitiveContains(query) }.prefix(8))
    }

    private var fileAutocompleteTaskId: String? {
        guard case .file = trigger, let sessionKey = store.activeSessionKey else { return nil }
        return sessionKey
    }

    var body: some View {
        let options = Self.choices(trigger: trigger, store: store)
        Group {
            if !options.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                                if index == 0 || (option.id.hasPrefix("skill:") && !options[index - 1].id.hasPrefix("skill:")) {
                                    Text(sectionTitle(option)).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
                                }
                                Button { apply(option) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(option.title).font(.caption.weight(.semibold))
                                        Text(option.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal, 12)
                                        .background(index == selection ? Color.accentColor.opacity(0.16) : Color.clear)
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(option.id).accessibilityLabel(option.title + "，" + option.subtitle)
                            }
                        }
                    }.frame(maxHeight: 200)
                        .onChange(of: selection) { _, index in
                            if options.indices.contains(index) { proxy.scrollTo(options[index].id) }
                        }
                }.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .task(id: fileAutocompleteTaskId) {
            guard fileAutocompleteTaskId != nil,
                  store.activeAutocompleteFiles.isEmpty,
                  !store.isLoadingActiveAutocompleteFiles,
                  !store.isDemoMode else { return }
            await store.loadAutocompleteRootFilesForActiveSession()
        }
    }
    private func sectionTitle(_ option: ComposerAutocompleteChoice) -> String {
        if case .file = trigger { return "工作区文件" }
        return option.id.hasPrefix("skill:") ? "技能" : "会话命令"
    }
    private func apply(_ option: ComposerAutocompleteChoice) {
        HCHaptics.light()
        switch trigger {
        case let .slash(_, range), let .file(_, range): onApplyReplacement(option.replacement, range)
        }
    }
}
