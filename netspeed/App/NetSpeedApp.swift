import SwiftUI
import ActivityKit
import UIKit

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
    @State private var keepAliveOn = UserDefaults.standard.object(forKey: "keepAliveOn") as? Bool ?? true
    @State private var diagText = ""
    @State private var lastSentDown = ""
    @State private var lastSentUp = ""
    @State private var tickCount = 0
    private let monitor = SpeedMonitor()

    var body: some View {
        VStack(spacing: 28) {
            Text("实时网速")
                .font(.title2.bold())

            Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                .font(.caption)
                .foregroundStyle(.secondary)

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

            PiPSourceView()
                .frame(width: 100, height: 1)
                .opacity(0.01)

            if activity == nil {
                Button("一键开启并隐藏（灵动岛 + 小窗保活）") {
                    startActivity()
                    PiPManager.shared.start()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("只开灵动岛") { startActivity() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            } else {
                Button("全部停止", role: .destructive) {
                    stopActivity()
                    PiPManager.shared.stop()
                }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }

            Toggle("后台保活（切后台也一直刷新）", isOn: $keepAliveOn)
                .padding(.horizontal)
                .onChange(of: keepAliveOn) { on in
                    UserDefaults.standard.set(on, forKey: "keepAliveOn")
                    if on && activity != nil { KeepAlive.shared.start() }
                    if !on { KeepAlive.shared.stop() }
                }

            Text("后台保活靠静音音频让系统不冻结 App，会费一点电。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if !diagText.isEmpty {
                Text(diagText)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
        }
        .padding()
        .onAppear { startTimer() }
        .onDisappear { timer?.invalidate() }
    }

    private func startTimer() {
        timer?.invalidate()
        _ = monitor.sample()
        timer = Timer(timeInterval: 1.0, repeats: true) { _ in
            let s = monitor.sample()
            downText = SpeedMonitor.format(s.down)
            upText = SpeedMonitor.format(s.up)
            updateActivity()
            PiPManager.shared.update(down: downText, up: upText)
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func startActivity() {
        let info = ActivityAuthorizationInfo()
        diagText = "实时活动权限: \(info.areActivitiesEnabled ? "开" : "关")"
        guard info.areActivitiesEnabled else { return }
        let attributes = NetSpeedAttributes(title: "实时网速")
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
            diagText += "\n活动已创建，当前活动数: \(Activity<NetSpeedAttributes>.activities.count)"
        } catch {
            diagText += "\n创建失败: \(error.localizedDescription)"
        }
        if keepAliveOn { KeepAlive.shared.start() }
    }

    private func updateActivity() {
        guard let activity else { return }
        tickCount += 1
        // Throttle: at most one update every 2 seconds, and only when changed.
        guard tickCount % 2 == 0 else { return }
        guard downText != lastSentDown || upText != lastSentUp else { return }
        lastSentDown = downText
        lastSentUp = upText
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        Task { await activity.update(.init(state: state, staleDate: nil)) }
    }

    private func stopActivity() {
        guard let activity else { return }
        let state = NetSpeedAttributes.ContentState(downText: downText, upText: upText)
        Task { await activity.end(.init(state: state, staleDate: nil), dismissalPolicy: .immediate) }
        self.activity = nil
        KeepAlive.shared.stop()
    }
}


/// Invisible anchor view the PiP VideoCall content source attaches to.
struct PiPSourceView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        PiPManager.shared.sourceView = view
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        PiPManager.shared.sourceView = uiView
    }
}
