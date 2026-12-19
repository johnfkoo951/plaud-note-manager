import AppKit
import SwiftUI

// Shared chrome for the three source panels (Plaud · CMDS · 최종본), so they
// read as one family: the same header row, the same tab look, the same copy
// menu. Each panel used to grow its own — a segmented Picker here, bold text
// there, a "Copy" word in one place and an icon in another.

/// The header row every source panel shares: what you are reading (plus a
/// detail such as the model), its tabs, then view and copy controls on the
/// right. One fixed height, so switching sources never makes the content jump.
struct SourcePanelHeader<Detail: View, Tabs: View, Trailing: View>: View {
    let title: String
    let systemImage: String
    var help: String = ""
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let tabs: () -> Tabs
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: AppUI.spacingS) {
            Label(title, systemImage: systemImage)
                .font(AppUI.sectionFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .help(help)
            detail()
                .layoutPriority(-1)
            tabs()
            Spacer(minLength: AppUI.spacingS)
            trailing()
        }
        .padding(.horizontal, AppUI.panelPadding)
        .frame(height: 40)
    }
}

/// Small monospaced caption beside a panel title — the model behind a final,
/// the engine behind a transcript. Truncates first when the pane narrows.
struct PanelDetailText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

/// Tabs inside a panel header, drawn like the Raw/Rendered control beside
/// them so the row reads as one set of segmented controls. Scrolls sideways
/// when Plaud brings more summary templates than the pane can fit.
struct PanelTabStrip<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip
            ScrollView(.horizontal, showsIndicators: false) { strip }
        }
    }

    private var strip: some View {
        HStack(spacing: 2) { content() }
            .padding(3)
            .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
    }
}

struct PanelTab: View {
    let title: String
    let isSelected: Bool
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(AppUI.controlFont)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(isSelected ? AppUI.selectedFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: AppUI.tightRadius))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// The copy menu every source panel shares. Items receive a `copy` function;
/// after a copy the icon turns into a check for a moment, so a menu that
/// closes on click still says it worked.
struct PanelCopyMenu<Items: View>: View {
    let help: String
    let items: (_ copy: @escaping (String) -> Void) -> Items

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    init(help: String,
         @ViewBuilder items: @escaping (_ copy: @escaping (String) -> Void) -> Items) {
        self.help = help
        self.items = items
    }

    var body: some View {
        Menu {
            items(copy)
        } label: {
            Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.clipboard")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(copied ? "복사했습니다" : help)
        .accessibilityLabel("복사")
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// The rounded card behind the speaker bar and the CMDS transcribe controls,
/// so the strips above a transcript look like one set.
extension View {
    func panelStripBackground() -> some View {
        padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: AppUI.tightRadius))
    }
}
