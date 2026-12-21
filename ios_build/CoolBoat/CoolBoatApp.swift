import SwiftUI
import UIKit
import AVFoundation

@main
struct CoolBoatApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func applicationDidBecomeActive(_ application: UIApplication) {
        application.isIdleTimerDisabled = true
        stopKeepAlive()
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        startKeepAlive()
        backgroundTask = application.beginBackgroundTask(withName: "CoolBoatServer") { [weak self] in
            self?.endBackgroundTask(application)
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        endBackgroundTask(application)
        stopKeepAlive()
    }

    private func endBackgroundTask(_ application: UIApplication) {
        guard backgroundTask != .invalid else { return }
        application.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// 用静音音频保持 App 在后台运行，Kindle 才能持续访问本机服务。
    /// 这是个人侧载常用做法；上架 App Store 时可能被审核要求说明理由。
    private func startKeepAlive() {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)

        let audio = AVAudioEngine()
        let node = AVAudioPlayerNode()
        audio.attach(node)
        audio.connect(node, to: audio.mainMixerNode, format: nil)
        let format = audio.mainMixerNode.outputFormat(forBus: 0)
        let frames = AVAudioFrameCount(max(1024, UInt32(format.sampleRate / 4)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            try? session.setActive(false)
            return
        }
        buffer.frameLength = frames
        if let channels = buffer.floatChannelData {
            for c in 0..<Int(format.channelCount) {
                channels[c]?.initialize(repeating: 0, count: Int(frames))
            }
        }
        node.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        do {
            try audio.start()
            node.play()
            engine = audio
            player = node
        } catch {
            try? session.setActive(false)
        }
    }

    private func stopKeepAlive() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false)
    }
}
