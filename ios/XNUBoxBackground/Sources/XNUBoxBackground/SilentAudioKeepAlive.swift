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
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var silentBuffer: AVAudioPCMBuffer?
    private var sampleRate: SampleRate
    private var running = false

    public init(sampleRate: SampleRate = .hz8000) {
        self.sampleRate = sampleRate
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
            rebuildAudioGraph()
            try start()
        } else {
            lock.lock()
            silentBuffer = nil
            lock.unlock()
        }
    }

    private func rebuildAudioGraph() {
        lock.lock()
        defer { lock.unlock() }

        engine?.stop()
        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate.rawValue,
            channels: 1,
            interleaved: false
        ) else {
            engine = nil
            playerNode = nil
            silentBuffer = nil
            return
        }

        // 1 секунда строго нулевых сэмплов (0.0) в памяти — минимум нагрузки на CPU/DSP.
        let frameCount = AVAudioFrameCount(sampleRate.rawValue)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            engine = nil
            playerNode = nil
            silentBuffer = nil
            return
        }
        buffer.frameLength = frameCount
        if let channelData = buffer.floatChannelData?[0] {
            memset(channelData, 0, Int(frameCount) * MemoryLayout<Float>.size)
        }

        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        newEngine.mainMixerNode.outputVolume = 0.0
        engine = newEngine
        playerNode = newPlayer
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
        let needsBuild = (engine == nil || playerNode == nil || silentBuffer == nil)
        lock.unlock()
        if needsBuild {
            rebuildAudioGraph()
        }

        lock.lock()
        defer { lock.unlock() }

        guard let activeEngine = engine, let activePlayer = playerNode, let buffer = silentBuffer else { return }
        if !activeEngine.isRunning {
            try activeEngine.start()
        }
        if !activePlayer.isPlaying {
            activePlayer.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
            activePlayer.play()
        }
        running = true
    }

    /// Временная пауза при системном прерывании (звонок, Siri, будильник).
    public func pause() {
        lock.lock()
        defer { lock.unlock() }
        playerNode?.pause()
        engine?.pause()
        running = false
    }

    /// Чистая остановка аудиосессии с `.notifyOthersOnDeactivation`.
    public func stop(notifyOthers: Bool = true) {
        lock.lock()
        let hadEngine = engine != nil
        playerNode?.stop()
        engine?.stop()
        running = false
        lock.unlock()

        if hadEngine {
            let options: AVAudioSession.SetActiveOptions = notifyOthers ? [.notifyOthersOnDeactivation] : []
            try? AVAudioSession.sharedInstance().setActive(false, options: options)
        }
    }

    /// Проверяет, активны ли сейчас устройства, чувствительные к постоянной аудиосессии (слуховые аппараты / HFP).
    public static func hasSensitiveHeadsetRoute() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { port in
            port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        }
    }
}
