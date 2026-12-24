import WidgetKit
import SwiftUI
import ActivityKit

@main
struct NetSpeedWidgetBundle: WidgetBundle {
    var body: some Widget {
        NetSpeedLiveActivity()
    }
}

struct NetSpeedLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NetSpeedAttributes.self) { context in
            // Lock screen / banner
            HStack(spacing: 16) {
                Label(context.state.downText, systemImage: "arrow.down")
                    .font(.headline)
                    .monospacedDigit()
                Label(context.state.upText, systemImage: "arrow.up")
                    .font(.headline)
                    .monospacedDigit()
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.state.downText, systemImage: "arrow.down")
                        .font(.headline)
                        .monospacedDigit()
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Label(context.state.upText, systemImage: "arrow.up")
                        .font(.headline)
                        .monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text("实时网速")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: "arrow.down")
            } compactTrailing: {
                Text(context.state.downText)
                    .font(.caption2)
                    .monospacedDigit()
            } minimal: {
                Image(systemName: "arrow.down")
            }
        }
    }
}
