import SwiftUI
import ActivityKit

@main
struct NetSpeedApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @State private var downText = "0 B/s"
    @State private var upText = "0 B/s"
    @State private var activity: Activity<NetSpeedAttributes>?
    @State private var timer: Timer?
    private let monitor = SpeedMonitor()

    var body: some View {
        VStack(spacing: 28) {
            Text("实时网速")
                .font(.title2.bold())

            VStack(spacing: 6) {
                Text("↓ 下载")
                    .foregroundStyle(.secondary)
                Text(downText)
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }

            VStack(spacing: 6) {
                Text("↑ 上传")
                    .foregroundStyle(.secondary)
                Text(upText)
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }

            if activity == nil {
                Button("开始灵动岛显示") { startActivity() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            } else {
                Button("停止灵动岛显示", role: .destructive) { stopActivity() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }

            Text("切到后台久了系统可能降低灵动岛刷新频率，点开 App 即可恢复。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .padding()
        .onAppear { startTimer() }
        .onDisappear { timer?.invalidate() }
    }

    private func startTimer() {
        timer?.invalidate()
        _ = monitor.sample()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            let s = monitor.sample()
            downText = SpeedMonitor.format(s.down)
            upText = SpeedMonitor.format(s.up)
            updateActivity()
        }
    }

    private func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = NetSpeedAttributes(title: "实时网速")
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        activity = try? Activity.request(
            attributes: attributes,
            content: .init(state: state, staleDate: nil),
            pushType: nil
        )
    }

    private func updateActivity() {
        guard let activity else { return }
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        Task { await activity.update(.init(state: state, staleDate: nil)) }
    }

    private func stopActivity() {
        guard let activity else { return }
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        Task { await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .immediate) }
        self.activity = nil
    }
}
