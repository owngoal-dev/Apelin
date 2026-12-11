import ActivityKit
import SwiftUI
import WidgetKit

/// Deploys to iOS 16.0 with ActivityKit weak-linked so the home widget runs from 16.0 and Live Activity from 16.2.
@main
struct ApelinWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ChatsWidget()
        if #available(iOS 16.2, *) {
            ChatsActivityWidget()
        }
    }
}

@available(iOS 16.2, *)
struct ChatsActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ChatActivityAttributes.self) { context in
            ChatsLockScreenView(state: context.state)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(verbatim: "Apelin").font(.rounded(.subheadline, .bold)).padding(.leading, WidgetSpacing.line)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    MarkView(size: 22, braces: .white).padding(.trailing, WidgetSpacing.line)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: WidgetSpacing.line) {
                        ChatWidgetSummary(snapshot: state)
                        ChatWidgetRows(snapshot: state, theme: .island, limit: 2)
                    }
                    .padding(WidgetSpacing.line).frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                MarkView(size: 22, braces: .white).frame(width: 26, alignment: .leading)
            } compactTrailing: {
                Text(verbatim: "\(state.totalCount)").font(.rounded(.title3, .bold))
                    .foregroundStyle(state.waitingCount > 0 ? WidgetTheme.island.amber : .white)
                    .contentTransition(.numericText()).frame(width: 26, alignment: .trailing)
                    .accessibilityLabel(Text(state.summaryLine ?? ""))
            } minimal: {
                MarkView(size: 24, braces: .white)
            }
            .widgetURL(state.mostUrgent?.link)
        }
    }
}

@available(iOS 16.2, *)
private struct ChatsLockScreenView: View {
    @Environment(\.colorScheme) private var colorScheme
    let state: ChatWidgetSnapshot

    var body: some View {
        let theme = WidgetTheme(colorScheme)
        VStack(alignment: .leading, spacing: WidgetSpacing.line) {
            ChatWidgetHeader(snapshot: state, theme: theme)
            ChatWidgetRows(snapshot: state, theme: theme, limit: 3)
        }
        .foregroundStyle(theme.ink).padding(WidgetSpacing.card)
        .animation(.easeInOut(duration: 0.35), value: state)
        .activityBackgroundTint(theme.ground).activitySystemActionForegroundColor(theme.green)
        .widgetURL(state.mostUrgent?.link)
    }
}
