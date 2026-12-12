import AppKit
import SwiftUI

enum AppAppearance: String, CaseIterable {
    static let preferenceKey = "appAppearance"

    case system
    case light
    case dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    /// The same choice for AppKit: nil follows the Mac.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// Sets the choice for the whole app. `preferredColorScheme` reaches only
    /// the SwiftUI windows; a panel AppKit opens on its own, such as Choose
    /// folder, follows the app's appearance.
    @MainActor
    func apply(to application: NSApplication = .shared) {
        application.appearance = nsAppearance
    }

    var label: AppearanceSettingsCopy {
        switch self {
        case .system: .system
        case .light: .light
        case .dark: .dark
        }
    }
}

enum AppearanceSettingsCopy: OwnerFacingCopy {
    case useLayout, noLayout, partialLayout
    case heading, system, light, dark, local, unavailable, changed, retry, position, loading

    var text: String {
        switch self {
        case .heading: "Appearance"
        case .useLayout: "Use theme layout"
        case .noLayout: "This theme has no supported layout. The standard layout stays in place."
        case .partialLayout: "Some parts of this layout are unavailable. Those views will stay standard."
        case .system: "Same as this Mac"
        case .light: "Light"
        case .dark: "Dark"
        case .local: "Local"
        case .unavailable: "Your saved theme is unavailable. Leverage will try it again next time you open the app."
        case .changed: "The theme folder changed. Leverage is keeping the current artwork until you choose again or reopen the app."
        case .retry: "The folder changed while the theme was loading. Choose again."
        case .position: "{number} of {total}"
        case .loading: "Loading"
        }
    }
}

/// Use the folder as the tile identity. Even two broken folders with the
/// same manifest ID each need their own keyboard and VoiceOver stop.
struct AppearanceChoice: Identifiable {
    let id: String
    let standard: AppAppearance?
    let theme: ThemeEntry?
    let title: String
    let detail: String?

    var label: String { [title, detail].compactMap { $0 }.joined(separator: ", ") }

    static func choices(_ entries: [ThemeEntry]) -> [Self] {
        let standard = AppAppearance.allCases.map {
            Self(id: $0.rawValue, standard: $0, theme: nil, title: $0.label.text, detail: nil)
        }
        let names = standard.map(\.title) + entries.compactMap { $0.manifest?.name }
        let counts = Dictionary(grouping: names, by: { $0.lowercased() })
        return standard + entries.map { entry in
            let folder = entry.folder.lastPathComponent
            let title = entry.manifest?.name ?? folder
            var detail = entry.local ? [AppearanceSettingsCopy.local.text] : []
            if title != folder && (entry.problem != nil || (counts[title.lowercased()]?.count ?? 0) > 1) {
                detail.append(folder)
            }
            return Self(id: entry.folder.absoluteString, standard: nil, theme: entry, title: title,
                        detail: detail.isEmpty ? nil : detail.joined(separator: " · "))
        }
    }
}

struct AppearanceSettingsView: View {
    let model: ThemeSelection
    @FocusState private var hasFocus: Bool
    @AccessibilityFocusState private var spoken: String?
    @State private var cursor: String?
    @State private var previewProblems: [URL: String] = [:]

    private var selection: String { model.activeFolder?.id.absoluteString ?? model.appearance.rawValue }

    var body: some View {
        let choices = AppearanceChoice.choices(model.entries)
        let current = choices.firstIndex { $0.id == (cursor ?? selection) } ?? 0
        let inspected = spoken.flatMap { id in choices.first { $0.id == id } } ?? choices[current]
        VStack(alignment: .leading, spacing: 8) {
            Text(AppearanceSettingsCopy.heading.text)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 3), spacing: 0) {
                        ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                            tile(choice, index: index, total: choices.count, focused: hasFocus && current == index)
                                .padding(4)
                        }
                    }
                }
                .frame(height: choices.count <= 3 ? 112 : choices.count <= 6 ? 224 : 256)
                .scrollBounceBehavior(.basedOnSize)
                .focusable()
                .focusEffectDisabled()
                .focused($hasFocus)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    let step = switch press.key {
                    case .leftArrow: -1
                    case .rightArrow: 1
                    case .upArrow: -3
                    default: 3
                    }
                    if choices.indices.contains(current + step) { cursor = choices[current + step].id }
                    return .handled
                }
                .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                    select(choices[current])
                    return .handled
                }
                .onChange(of: model.scan, initial: true) { _, _ in
                    previewProblems.removeAll()
                    cursor = selection
                    hasFocus = true
                    reader.scrollTo(selection)
                }
                .onChange(of: selection) { _, id in
                    cursor = id
                    reader.scrollTo(id)
                }
                .onChange(of: cursor) { _, id in if let id { reader.scrollTo(id) } }
                .onChange(of: spoken) { _, id in if let id { cursor = id } }
            }

            if let theme = model.activeTheme {
                if model.availableLayout != ThemeLayout() {
                    Toggle(AppearanceSettingsCopy.useLayout.text,
                           isOn: Binding(get: { model.usesLayout }, set: { model.useLayout($0) }))
                        .toggleStyle(.switch)
                    if theme.manifest.capabilities?.skipped == true {
                        warning(AppearanceSettingsCopy.partialLayout.text)
                    }
                } else {
                    Text(AppearanceSettingsCopy.noLayout.text).font(.callout).foregroundStyle(.secondary)
                }
            }

            if let issue = problem(inspected) {
                warning(inspected.label + " — " + issue)
            } else if let notice = model.notice {
                warning(notice)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ choice: AppearanceChoice) -> String? {
        guard let entry = choice.theme else { return nil }
        let warning = choice.id == selection ? model.activeTheme?.warning : nil
        let issues = [entry.problem, model.problems[entry.id], previewProblems[entry.id], warning].compactMap { $0 }
        return issues.isEmpty ? nil : issues.joined(separator: " ")
    }

    private func select(_ choice: AppearanceChoice) {
        hasFocus = true
        cursor = choice.id
        if let standard = choice.standard {
            model.choose(standard)
        } else if let entry = choice.theme {
            model.choose(entry)
        }
    }

    private func tile(_ choice: AppearanceChoice, index: Int, total: Int, focused: Bool) -> some View {
        let selected = choice.id == selection
        let loading = choice.theme.map { $0.id == model.pending } == true
        let issue = problem(choice)
        let position = AppearanceSettingsCopy.position.text
            .replacingOccurrences(of: "{number}", with: String(index + 1))
            .replacingOccurrences(of: "{total}", with: String(total))
        let value = [position, loading ? AppearanceSettingsCopy.loading.text : nil, issue]
            .compactMap { $0 }.joined(separator: ", ")

        return Button {
            select(choice)
        } label: {
            VStack(spacing: 6) {
                AppearancePreview(choice: choice, scan: model.scan) { folder, error in
                    previewProblems[folder] = error
                }
                .overlay(alignment: .topTrailing) {
                    if loading || selected || issue != nil {
                        HStack(spacing: 4) {
                            if loading { ProgressView().controlSize(.mini) }
                            if issue != nil { Image(systemName: "exclamationmark.triangle.fill") }
                            if selected { Image(systemName: "checkmark.circle.fill") }
                        }
                        .font(.system(size: 17))
                        .foregroundStyle(.white)
                        .padding(2)
                        .background(.black.opacity(0.80), in: Capsule())
                        .padding(5)
                    }
                }
                .accessibilityHidden(true)

                VStack(spacing: 2) {
                    Text(verbatim: choice.title)
                        .font(.callout.weight(selected ? .semibold : .regular))
                    if let detail = choice.detail {
                        Text(verbatim: detail)
                            .font(.caption)
                            .truncationMode(.middle)
                    }
                }
                .lineLimit(1)
            }
            .padding(5)
            .frame(maxWidth: .infinity)
            .frame(height: choice.detail == nil ? 104 : 120)
            .contentShape(Rectangle())
            .background(.background.opacity(selected ? 0.88 : 0.38), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.20), lineWidth: selected ? 2 : 1)
            }
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary, lineWidth: 1.5).padding(-4)
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(choice.theme?.problem != nil)
        .accessibilityLabel(choice.label)
        .accessibilityValue(value)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityFocused($spoken, equals: choice.id)
        .help([choice.label, issue].compactMap { $0 }.joined(separator: " — "))
    }
}
