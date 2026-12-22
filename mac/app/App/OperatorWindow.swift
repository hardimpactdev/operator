import SwiftUI
import DesignKit

/// The main window: the sidebar on the frosted shell, one page in the shell's rounded container.
struct OperatorWindow: View {
    @Bindable var model: AppModel
    static let sidebarWidth: CGFloat = 220

    var body: some View {
        KitShell(sidebarWidth: Self.sidebarWidth) {
            OperatorSidebar(model: model)
        } content: {
            PageView(page: model.page, model: model)
        }
        .kitAppearance()
    }
}

/// The status card while the models get ready, the sections, and Settings at the bottom.
struct OperatorSidebar: View {
    @Bindable var model: AppModel
    /// Where the container's top bar ends: its inset from the window's top plus its height, less
    /// the bar's 0.5 pt bottom hairline, so the card's top border and the hairline share one line.
    static let topHeight = Kit.shellInset + Kit.containerBarHeight - 0.5

    var body: some View {
        let card = model.loadingCard
        VStack(alignment: .leading, spacing: 0) {
            // The top area: the window controls at its left, no global actions yet. With the card,
            // as tall as the container's inset and top bar, so the card's top edge runs on the
            // line of the bar's bottom hairline.
            Color.clear.frame(height: card == nil ? Kit.barHeight : Self.topHeight)

            if let card {
                StatusCard(card: card)
                    .padding(.horizontal, Kit.sidebarInset)
                    .padding(.bottom, Kit.columnMargin)
                    .transition(.opacity)
            }

            ScrollView {
                VStack(spacing: 1) {
                    ForEach(model.sections) { page in
                        KitSidebarRow(page.title, icon: page.icon, count: count(page), selected: model.page == page) {
                            model.page = page
                        }
                    }
                }
                .padding(.horizontal, Kit.sidebarInset)
            }
            .scrollIndicators(.never)

            KitSidebarRow(Page.settings.title, icon: Page.settings.icon, selected: model.page == .settings) {
                model.page = .settings
            }
            .help("Settings (⌘,)")
            .padding(.horizontal, Kit.sidebarInset)
            .padding(.bottom, Kit.sidebarInset)
        }
        .animation(Kit.Motion.base, value: card == nil)
    }

    /// The Dictionary's word count while it is on, as the Tauri app showed it.
    private func count(_ page: Page) -> Int? {
        if page == .saved { return model.commands?.saved.items.count }
        if page == .triggers { return model.commands?.triggers.items.count }
        guard page == .dictionary, model.dictionary.enabled else { return nil }
        let count = model.dictionary.terms.count
        return count > 0 ? count : nil
    }
}

/// The models download or load (the card shows only then; recording has the
/// overlay pill). The title, the worker's message, and a progress bar that fills while the length
/// is known and sweeps otherwise.
struct StatusCard: View {
    let card: LoadingCard

    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.s) {
            Text(card.title).font(.kitTitle).lineLimit(1)
            Text(verbatim: card.message)
                .font(.kitDetail)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Kit.Space.m) {
                KitProgressBar(value: card.progress, label: "Getting ready")
                if let progress = card.progress {
                    Text(verbatim: "\(Int((progress * 100).rounded()))%")
                        .font(.kitDetail.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            .padding(.top, Kit.Space.xxs)
        }
        .padding(Kit.sidebarInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.kitField, in: shape)
        .overlay(shape.strokeBorder(Color.kitSeparator, lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Kit.Radius.row, style: .continuous) }
}

/// The notices at the top of a page (`AppModel.notices`), one group each.
struct PageNotices: View {
    let notices: [PageNotice]

    var body: some View {
        if !notices.isEmpty {
            VStack(spacing: 8) {
                ForEach(notices) { notice in
                    KitGroup { box(notice) }
                }
            }
        }
    }

    private func box(_ notice: PageNotice) -> some View {
        KitNotice(notice.text, icon: notice.icon, tone: Self.tone(notice.tone)) {
            HStack(spacing: Kit.Space.s) {
                ForEach(notice.actions.indices, id: \.self) { index in
                    Button(notice.actions[index].title) { notice.actions[index].run() }
                        .buttonStyle(.kit)
                }
            }
        }
    }

    private static func tone<Action: View>(_ tone: PageNotice.Tone) -> KitNotice<Action>.Tone {
        switch tone {
        case .info: .info
        case .warning: .warning
        case .error: .error
        }
    }
}
