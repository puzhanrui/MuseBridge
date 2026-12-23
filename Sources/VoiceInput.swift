import AVFoundation
import Foundation
import Speech

/// 中文语音转文字（iOS 15 Speech 框架）。
/// 点麦克风开始、再点停止；识别结果实时回填输入框，可编辑后再发，不自动发送。
/// 只记事件不记内容：日志由调用方通过 onEvent 回调记（不带识别文字）。
@MainActor
final class VoiceInputController: ObservableObject {
    @Published private(set) var isRecording = false
    /// 本次录音累计识别出的文字（不含录音前输入框已有的内容）。
    @Published private(set) var transcript = ""
    /// 出错提示（权限/不可用），界面弹提示后自行清空。
    @Published var errorMessage: String?

    var onEvent: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    func toggle() {
        if isRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRecording else { return }
        guard let recognizer = recognizer, recognizer.isAvailable else {
            fail("这台手机的中文语音识别暂时不可用，先打字发吧。", event: "voice_unavailable")
            return
        }
        // 先要语音识别权限，再要麦克风权限，任一被拒都明确提示去设置开。
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch status {
                case .authorized:
                    self.requestMicrophoneAndBegin(recognizer: recognizer)
                case .denied, .restricted:
                    self.fail("语音识别权限没开。去「设置 → Muse」打开语音识别和麦克风，再点麦克风。",
                              event: "voice_speech_denied")
                case .notDetermined:
                    self.fail("语音识别权限还没决定，再点一次麦克风试试。",
                              event: "voice_speech_undetermined")
                @unknown default:
                    self.fail("语音识别权限状态异常，先打字发吧。", event: "voice_speech_unknown")
                }
            }
        }
    }

    private func requestMicrophoneAndBegin(recognizer: SFSpeechRecognizer) {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard granted else {
                    self.fail("麦克风权限没开。去「设置 → Muse」打开麦克风，再点麦克风。",
                              event: "voice_mic_denied")
                    return
                }
                self.beginRecording(recognizer: recognizer)
            }
        }
    }

    private func beginRecording(recognizer: SFSpeechRecognizer) {
        stopEngineOnly()
        transcript = ""
        errorMessage = nil

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            fail("录音启动失败（音频会话），先打字发吧。", event: "voice_session_fail")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 设备支持离线识别就用离线，不支持走系统在线识别（中文离线包不一定有）。
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        let engine = AVAudioEngine()
        audioEngine = engine
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopEngineOnly()
            fail("录音启动失败，先打字发吧。", event: "voice_engine_fail")
            return
        }

        isRecording = true
        onEvent?("voice_start")
        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let result = result {
                    self.transcript = result.bestTranscription.formattedString
                    if result.isFinal {
                        self.finishRecording(event: "voice_final")
                    }
                }
                if error != nil, self.isRecording {
                    // 识别中途出错（如网络断、说太久）：保留已识别文字，停录音。
                    self.finishRecording(event: "voice_error")
                    if self.transcript.isEmpty {
                        self.errorMessage = "没听清或识别中断，再点麦克风说一次。"
                    }
                }
            }
        }
    }

    func stop() {
        guard isRecording else { return }
        finishRecording(event: "voice_stop")
    }

    private func finishRecording(event: String) {
        let hadText = !transcript.isEmpty
        stopEngineOnly()
        isRecording = false
        onEvent?(event + (hadText ? "_text" : "_empty"))
    }

    private func stopEngineOnly() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        try? AVAudioSession.sharedInstance().setActive(
            false, options: .notifyOthersOnDeactivation)
    }

    private func fail(_ message: String, event: String) {
        isRecording = false
        errorMessage = message
        onEvent?(event)
    }
}
