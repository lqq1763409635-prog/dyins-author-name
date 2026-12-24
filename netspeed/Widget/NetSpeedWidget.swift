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
                Text(context.state.downText)
                    .font(.headline)
                    .monospacedDigit()
                Label(context.state.upText, systemImage: "arrow.up")
                    .font(.headline)
                    .monospacedDigit()
            }
            .padding()
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(context.state.downText)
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
                    .font(.caption2)
            } compactTrailing: {
                Text(context.state.downText)
                    .font(.caption2)
                    .monospacedDigit()
            } minimal: {
                Text(context.state.downText)
                    .font(.caption2)
                    .monospacedDigit()
            }
        }
    }
}
