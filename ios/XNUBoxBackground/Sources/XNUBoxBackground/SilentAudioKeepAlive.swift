import AVFoundation
import Foundation

/// Минимальный тихий PCM-цикл в памяти (0.0 samples, 8–16 kHz mono) для удержания
/// фоновой работы sshd, локальных серверов и ботов без остановки музыки пользователя.
public final class SilentAudioKeepAlive: @unchecked Sendable {
    public enum SampleRate: Double, CaseIterable, Identifiable, Sendable {
        case hz8000 = 8000
        case hz12000 = 12000
        case hz16000 = 16000

        public var id: Double { rawValue }
        public var label: String { "\(Int(rawValue / 1000)) kHz mono" }
    }

    private let lock = NSLock()
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var silentBuffer: AVAudioPCMBuffer?
    private var sampleRate: SampleRate
    private var running = false

    public init(sampleRate: SampleRate = .hz8000) {
        self.sampleRate = sampleRate
        rebuildAudioGraph()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func updateSampleRate(_ newRate: SampleRate) throws {
        lock.lock()
        let wasRunning = running
        sampleRate = newRate
        lock.unlock()

        if wasRunning {
            stop(notifyOthers: false)
        }
        rebuildAudioGraph()
        if wasRunning {
            try start()
        }
    }

    private func rebuildAudioGraph() {
        lock.lock()
        defer { lock.unlock() }

        engine.stop()
        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate.rawValue,
            channels: 1,
            interleaved: false
        ) else {
            silentBuffer = nil
            return
        }

        // 1 секунда строго нулевых сэмплов (0.0) в памяти — минимум нагрузки на CPU/DSP.
        let frameCount = AVAudioFrameCount(sampleRate.rawValue)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            silentBuffer = nil
            return
        }
        buffer.frameLength = frameCount
        if let channelData = buffer.floatChannelData?[0] {
            memset(channelData, 0, Int(frameCount) * MemoryLayout<Float>.size)
        }

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0
        silentBuffer = buffer
    }

    /// Активирует AVAudioSession (.playback + обязательный .mixWithOthers) и запускает тихую петлю.
    public func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playback,
            mode: .default,
            options: [.mixWithOthers]
        )
        try session.setActive(true)

        lock.lock()
        defer { lock.unlock() }

        guard let buffer = silentBuffer else { return }
        if !engine.isRunning {
            try engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
            playerNode.play()
        }
        running = true
    }

    /// Временная пауза при системном прерывании (звонок, Siri, будильник).
    public func pause() {
        lock.lock()
        defer { lock.unlock() }
        playerNode.pause()
        engine.pause()
        running = false
    }

    /// Чистая остановка аудиосессии с `.notifyOthersOnDeactivation`.
    public func stop(notifyOthers: Bool = true) {
        lock.lock()
        playerNode.stop()
        engine.stop()
        running = false
        lock.unlock()

        let options: AVAudioSession.SetActiveOptions = notifyOthers ? [.notifyOthersOnDeactivation] : []
        try? AVAudioSession.sharedInstance().setActive(false, options: options)
    }

    /// Проверяет, активны ли сейчас устройства, чувствительные к постоянной аудиосессии (слуховые аппараты / HFP).
    public static func hasSensitiveHeadsetRoute() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { port in
            port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        }
    }
}
