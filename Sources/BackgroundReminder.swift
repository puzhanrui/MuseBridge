import AVFoundation
import Foundation
import UIKit
import UserNotifications

/// 后台提醒：静音音频保活（UIBackgroundModes = audio，做法参考 CF签到 外壳）
/// + 本地通知。默认关，设置页开关控制；开启后 App 切后台也不被系统挂起，
/// 长轮询继续跑，收到 Muse 新消息弹本地通知。代价是费一点电。
/// 只记事件不记内容：日志由 AppState 通过 onEvent 回调记。
final class BackgroundReminder: NSObject {
    static let shared = BackgroundReminder()

    var onEvent: ((String) -> Void)?

    private var player: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private(set) var isKeepAliveRunning = false

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioInterrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
    }

    // MARK: - 通知权限与发送

    /// 申请通知权限（alert/sound/badge）。已决定过则直接回当前结果。
    func requestNotificationAuthorization(completion: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    func notificationAuthorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async { completion(settings.authorizationStatus) }
        }
    }

    /// 后台收到 Muse 新消息时弹本地通知；点通知系统自动把 App 带到前台。
    func notify(messageId: Int, summary: String, topicName: String = "") {
        let content = UNMutableNotificationContent()
        content.title = topicName.isEmpty ? "Muse" : "Muse · \(topicName)"
        content.body = summary
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "muse-msg-\(messageId)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            DispatchQueue.main.async {
                self?.onEvent?(error == nil ? "notify_posted" : "notify_fail")
            }
        }
    }

    // MARK: - 静音保活

    func startKeepAlive() {
        beginBackgroundTask()
        startSilentAudio()
    }

    func stopKeepAlive() {
        endBackgroundTask()
        stopSilentAudio()
    }

    /// 语音录音结束/音频被打断后，若保活还开着就恢复静音循环。
    /// 也作看门狗：静音循环被系统停掉（isPlaying=false）时重启，
    /// 避免开关开着但保活实际已死、新消息不弹窗。
    func resumeKeepAliveIfNeeded(enabled: Bool) {
        guard enabled else { return }
        if isKeepAliveRunning, player?.isPlaying == true { return }
        if isKeepAliveRunning {
            onEvent?("keepalive_watchdog_restart")
        }
        startKeepAlive()
    }

    var keepAliveStatusText: String {
        if isKeepAliveRunning, player?.isPlaying == true { return "保活运行中" }
        if isKeepAliveRunning { return "保活已停，正在恢复" }
        return "保活未运行"
    }

    @objc private func audioInterrupted(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue),
              type == .ended,
              player != nil,
              player?.isPlaying == false
        else { return }
        // 中断（如来电）结束、静音循环被系统停掉时恢复；
        // player 还在说明保活开关没关（关开关会把 player 置空）。
        startSilentAudio()
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func startSilentAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(contentsOf: silenceFileURL())
            player.numberOfLoops = -1
            player.volume = 0
            player.play()
            self.player = player
            isKeepAliveRunning = true
            onEvent?("keepalive_start")
        } catch {
            isKeepAliveRunning = false
            onEvent?("keepalive_fail")
        }
    }

    private func stopSilentAudio() {
        let wasRunning = isKeepAliveRunning
        player?.stop()
        player = nil
        isKeepAliveRunning = false
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
        if wasRunning { onEvent?("keepalive_stop") }
    }

    /// 1 秒静音 WAV（8kHz 单声道 16-bit），运行时生成，仓库不带音频文件。
    private func silenceFileURL() throws -> URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("muse-silence.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var data = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        let sampleRate: UInt32 = 8000
        data.append(contentsOf: "RIFF".utf8)
        u32(36 + sampleRate * 2)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        u32(16)
        u16(1)              // PCM
        u16(1)              // 单声道
        u32(sampleRate)
        u32(sampleRate * 2)
        u16(2)
        u16(16)
        data.append(contentsOf: "data".utf8)
        u32(sampleRate * 2)
        data.append(Data(count: Int(sampleRate) * 2))
        try data.write(to: url)
        return url
    }
}

extension BackgroundReminder: UNUserNotificationCenterDelegate {
    /// 前台收到通知不弹横幅（消息就在眼前），后台才弹。
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(UIApplication.shared.applicationState == .active ? [] : [.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        onEvent?("notify_tapped")
        completionHandler()
    }
}
