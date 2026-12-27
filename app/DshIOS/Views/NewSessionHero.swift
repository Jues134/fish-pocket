import SwiftUI

/// The middle of the page a conversation starts on, on this phone (`ConversationView`) or on a
/// computer (`RemoteNewSessionPage`): the headline, then what is chosen before it starts. The
/// headline steps aside for the keyboard, and where the page is too short for it.
struct NewSessionHero<Choices: View>: View {
    let keyboardUp: Bool
    @ViewBuilder let choices: () -> Choices
    /// The page's free height: a short one drops the headline.
    @State private var height: CGFloat = .infinity
    /// iPhone Duo held partly open like a laptop: where the fold crosses the page.
    @State private var fold: CGFloat?

    var body: some View {
        let showsHeadline = !keyboardUp && min(height, fold ?? .infinity) >= 220
        VStack(spacing: 14) {
            if showsHeadline {
                // The web's headline (`conversation.hero.headline`), so both shells greet the same way.
                Text("探索未至之境").font(.system(size: 34, weight: .bold)).foregroundStyle(Palette.ink)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
            }
            choices()
        }
        .padding(.horizontal, 24)
        // Centred in what is above the fold, when there is one.
        .frame(maxWidth: .infinity, maxHeight: fold ?? .infinity)
        .frame(maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture { dismissKeyboard() }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("NewSessionHero.height"); height = $0 }
        .onGeometryChange(for: CGFloat?.self) { proxy in
            proxy.fold.flatMap { $0.width > $0.height ? $0.minY : nil }
        } action: { fold = $0 }
        .animation(.snappy(duration: 0.2), value: showsHeadline)
    }
}

/// One thing to choose before a conversation starts, as the pill a menu or a button opens from.
struct NewSessionChip<Icon: View>: View {
    let title: String
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 8) {
            icon().foregroundStyle(Palette.secondary)
            Text(title).foregroundStyle(Palette.ink).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .background(Palette.field, in: Capsule())
        .hitTarget()
    }
}

extension NewSessionChip where Icon == Image {
    init(title: String, systemImage: String) {
        self.init(title: title) { Image(systemName: systemImage) }
    }
}

/// Where the conversation runs: this phone, or one of the computers connected over remote control.
/// Only for someone who has connected one.
struct NewSessionDeviceChip: View {
    /// Nil is this phone.
    let current: RemoteDevice?
    /// Another one than `current`; nil is this phone.
    let pick: (RemoteDevice?) -> Void
    @Environment(AppModel.self) private var app

    static var phone: String { String(localized: "本机") }

    var body: some View {
        let name = current?.name ?? Self.phone
        Menu {
            NewSessionChoice(name: Self.phone, symbol: ThisDevice.symbol, on: current == nil) { pick(nil) }
            Section("在电脑上") {
                ForEach(app.remote.devices) { device in
                    NewSessionChoice(name: device.online ? device.name : String(localized: "\(device.name)（离线）"), symbol: device.symbol, on: device.id == current?.id) { pick(device) }
                        .disabled(!device.online)
                }
            }
        } label: {
            NewSessionChip(title: name, systemImage: current?.symbol ?? ThisDevice.symbol)
        }
        // Where it opens upward (a wide window), the system turned the list over: this phone last.
        .menuOrder(.fixed)
        .accessibilityLabel(Text("设备：\(name)"))
    }
}

/// One of a chip's menu, ticked when it is the chosen one, which leaves its picture where it is.
struct NewSessionChoice: View {
    let name: String
    var detail: String?
    var symbol: String?
    let on: Bool
    let pick: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { _ in if !on { Haptics.select(); pick() } })) {
            if let symbol { Label(name, systemImage: symbol) } else { Text(name) }
            if let detail, !detail.isEmpty { Text(detail) }
        }
        // The app's switches are green (`AppSwitchStyle`), and in a menu so were the pictures, over grey words.
        .toggleStyle(.automatic)
        .tint(Palette.ink)
    }
}

/// Its views in rows, centred, each row as full as it gets: side by side where they fit, one above
/// the other in a narrow window (iPhone Duo closed, Split View), instead of folding a name onto two
/// lines. Views with nothing to show (a chip with no options yet) take no space and no gap.
struct NewSessionChips: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(subviews, width: proposal.width)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = rows(subviews, width: bounds.width)
        let shown = Set(rows.flatMap { $0.items.map(\.index) })
        for index in subviews.indices where !shown.contains(index) {
            subviews[index].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .zero)
        }
        var y = bounds.minY
        for row in rows {
            var x = bounds.midX - row.width / 2
            for item in row.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(_ subviews: Subviews, width: CGFloat?) -> [Row] {
        let limit = width ?? .infinity
        var rows: [Row] = []
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            guard size.width > 0 else { continue }
            if size.width > limit { size = subviews[index].sizeThatFits(ProposedViewSize(width: limit, height: nil)) }
            if let last = rows.last, last.width + spacing + size.width <= limit {
                rows[rows.count - 1].items.append((index, size))
                rows[rows.count - 1].width += spacing + size.width
                rows[rows.count - 1].height = max(last.height, size.height)
            } else {
                rows.append(Row(items: [(index, size)], width: size.width, height: size.height))
            }
        }
        return rows
    }
}
