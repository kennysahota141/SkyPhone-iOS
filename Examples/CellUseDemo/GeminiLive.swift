import AVFoundation
import Foundation

/// Microphone samples for Gemini. Runs on the audio thread.
final class LiveMic: @unchecked Sendable {
    private let lock = NSLock()
    private var resampler: VoiceResampler?
    private var sink: AsyncStream<(Data, Int)>.Continuation?
    private var silent = false
    private var pending = Data()

    func start(_ sink: AsyncStream<(Data, Int)>.Continuation) {
        lock.lock(); defer { lock.unlock() }
        self.sink = sink
        resampler = nil
        pending = Data()
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        sink?.finish()
        sink = nil
    }
    /// Sends silence while the speaker plays, so Gemini doesn't hear itself.
    func silence(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        silent = on
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let sink, let samples = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        if resampler == nil { resampler = VoiceResampler(from: buffer.format.sampleRate) }
        guard var current = resampler else { return }
        pending.append(current.convert(UnsafeBufferPointer(start: samples[0], count: Int(buffer.frameLength)), silent: silent))
        resampler = current
        // About a tenth of a second per message.
        guard pending.count >= current.rate / 5 else { return }
        sink.yield((pending, current.rate))
        pending = Data()
    }

    static func tap(_ mic: LiveMic) -> AVAudioNodeTapBlock { { buffer, _ in mic.append(buffer) } }
}

/// Plays Gemini's 24 kHz voice as it arrives.
@MainActor final class LiveSpeaker {
    private static let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var busyUntil = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var speaking: Bool { now < busyUntil + 0.35 }

    /// Headphones can't be heard by the microphone.
    static var audible: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.isEmpty || !outputs.allSatisfy { [.headphones, .bluetoothHFP, .bluetoothLE].contains($0.portType) }
    }

    func play(_ pcm: Data) {
        guard ready(), let player, let engine, engine.isRunning else { return }
        let count = pcm.count / 2
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(count)),
              let output = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                output[index] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
            }
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying { try? player.playAudio() }
        busyUntil = max(busyUntil, now) + Double(count) / 24_000
    }

    /// The owner interrupted, or the session ended.
    func hush() {
        player?.stop()
        busyUntil = 0
    }

    func stop() {
        hush()
        engine?.stop()
        engine = nil
        player = nil
    }

    private func ready() -> Bool {
        if engine?.isRunning == true { return true }
        let audio = AVAudioEngine(), node = AVAudioPlayerNode()
        audio.attach(node)
        do {
            try audio.connectNode(node, to: audio.mainMixerNode, format: Self.format)
            try audio.start()
        } catch { return false }
        engine = audio
        player = node
        return true
    }
}

/// One WebSocket to Gemini. Reconnects are decided by the session.
@MainActor final class GeminiLink {
    enum Ending: Equatable { case closed(String), failed }
    private var socket: URLSessionWebSocketTask?
    private var outbox: AsyncStream<String>.Continuation?
    private var tasks = [Task<Void, Never>]()
    private static let http = URLSession(configuration: .ephemeral)

    func open(key: String, setup: String, event: @escaping @MainActor (GeminiEvent) -> Void,
              ended: @escaping @MainActor (Ending) -> Void) throws {
        close()
        var address = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        address?.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = address?.url else { throw GlideError("That Gemini key can’t be used.") }
        let socket = Self.http.webSocketTask(with: url)
        socket.maximumMessageSize = 16 * 1024 * 1024
        self.socket = socket
        // Old sound is worthless. Keep only the newest messages when offline.
        let (queue, outbox) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(60))
        self.outbox = outbox
        socket.resume()
        tasks.append(Task {
            do {
                try await socket.send(.string(setup))
                for await message in queue { try await socket.send(.string(message)) }
            } catch { }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let data: Data
                    switch try await socket.receive() {
                    case .data(let value): data = value
                    case .string(let value): data = Data(value.utf8)
                    @unknown default: continue
                    }
                    guard !Task.isCancelled, self?.socket === socket else { return }
                    for item in GeminiWire.events(data) { event(item) }
                } catch {
                    guard !Task.isCancelled, let self, self.socket === socket else { return }
                    let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    self.close()
                    ended(reason.isEmpty ? .failed : .closed(reason))
                    return
                }
            }
        })
    }

    func send(_ message: String) { outbox?.yield(message) }

    func close() {
        outbox?.finish()
        outbox = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        for task in tasks { task.cancel() }
        tasks = []
    }
}
