import SwiftUI
import WidgetKit

struct ChatsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ChatWidgetStore.widgetKind, provider: ChatsProvider()) { ChatsWidgetView(snapshot: $0.snapshot) }
            .configurationDisplayName(Text("Chats"))
            .description(Text("The chats that are working or waiting for your approval."))
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct ChatsEntry: TimelineEntry {
    var date = Date()
    let snapshot: ChatWidgetSnapshot
}

struct ChatsProvider: TimelineProvider {
    func placeholder(in _: Context) -> ChatsEntry {
        ChatsEntry(snapshot: .empty)
    }

    func getSnapshot(in _: Context, completion: @escaping (ChatsEntry) -> Void) {
        completion(ChatsEntry(snapshot: ChatWidgetStore.read()))
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<ChatsEntry>) -> Void) {
        completion(Timeline(entries: [ChatsEntry(snapshot: ChatWidgetStore.read())], policy: .never))
    }
}

struct ChatsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: ChatWidgetSnapshot

    var body: some View {
        let theme = WidgetTheme(colorScheme)
        Group {
            if family == .systemSmall {
                smallView(snapshot.chats.first, theme: theme)
            } else {
                mediumView(theme: theme)
            }
        }
        .foregroundStyle(theme.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetGround(theme.ground)
    }

    private func smallView(_ chat: ChatWidgetSnapshot.Chat?, theme: WidgetTheme) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MarkView(size: 26, braces: theme.braces)
            Spacer(minLength: 6)
            if let chat {
                HStack(spacing: 6) {
                    StatusDot(color: theme.color(for: chat.status))
                    Text(chat.statusLine).font(.rounded(.footnote, .semibold))
                        .foregroundStyle(chat.status == .done ? theme.ink.opacity(0.5) : theme.color(for: chat.status))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                Text(verbatim: chat.title).font(.rounded(.callout, .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
                Text(verbatim: chat.projectName).font(.rounded(.footnote)).opacity(0.5).lineLimit(1).padding(.top, 3)
            } else {
                emptyView
            }
        }
        .accessibilityElement(children: .combine).widgetURL(chat?.link)
    }

    private func mediumView(theme: WidgetTheme) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ChatWidgetHeader(snapshot: snapshot, theme: theme)
            Spacer(minLength: 12)
            if snapshot.chats.isEmpty {
                emptyView
            } else {
                ChatWidgetRows(snapshot: snapshot, theme: theme, limit: 3, spacing: 9, linksRows: true)
                Spacer(minLength: 0)
            }
        }
    }

    private var emptyView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("New Chat").font(.rounded(.callout, .semibold))
            Text("No messages yet. Tap to start a chat.").font(.rounded(.footnote)).opacity(0.5)
        }
        .accessibilityElement(children: .combine)
    }
}
