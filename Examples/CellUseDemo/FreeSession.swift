import AVFoundation
import CellUse
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import Observation
import Speech
import UIKit

/// The microphone callback runs on an audio thread. Only this box crosses over.
private final class SpeechFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func use(_ next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        defer { lock.unlock() }
        request?.endAudio()
        request = next
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        request?.append(buffer)
    }
}

private struct SpeechUpdate: Sendable {
    let turn: Int
    let text: String
    let ended: Bool
}

/// Reads answers aloud with the iPhone's own voice.
@MainActor private final class AnswerVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let voice = AVSpeechSynthesizer()
    private var finished: (@MainActor () -> Void)?

    override init() {
        super.init()
        voice.delegate = self
    }

    func say(_ text: String, finished: @escaping @MainActor () -> Void) {
        stop()
        self.finished = finished
        voice.speak(AVSpeechUtterance(string: text))
    }

    func stop() {
        finished = nil
        if voice.isSpeaking { voice.stopSpeaking(at: .immediate) }
    }

    private func ended() {
        let callback = finished
        finished = nil
        callback?()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.ended() }
    }
}

/// Voice control without an account. Speech, screen text and planning all stay
/// on this iPhone, unless the owner adds a key for an online model and agrees to
/// share the screen for "Sky" requests. Every action needs a fresh screen from the paired session.
@MainActor @Observable final class FreeSession {
    enum State { case off, connecting, listening, working }
    private(set) var state = State.off
    private(set) var heard = ""
    private(set) var status = ""
    var active: Bool { state != .off }
    /// True once the microphone keeps the app running in the background.
    private(set) var recording = false

    @ObservationIgnored private weak var model: ProbeModel?
    @ObservationIgnored private var device: DeviceSession?
    @ObservationIgnored private var start: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var noteTimer: Task<Void, Never>?
    @ObservationIgnored private let feed = SpeechFeed()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var sink: AsyncStream<SpeechUpdate>.Continuation?
    @ObservationIgnored private var observers = [NSObjectProtocol]()
    @ObservationIgnored private let launcher = PairedLauncher()
    @ObservationIgnored private let activity = SessionActivity()
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var turnStarted = 0.0
    @ObservationIgnored private var hearing = ""
    @ObservationIgnored private var changedAt = 0.0
    @ObservationIgnored private var quickFailures = 0
    @ObservationIgnored private var lastCommand = 0.0
    @ObservationIgnored private var announced = false
    @ObservationIgnored private let voice = AnswerVoice()
    @ObservationIgnored private var talkingUntil = 0.0
    @ObservationIgnored private var recent = [String]()
    /// commands: fixed phrases and "Sky". live: Gemini hears and watches
    /// continuously. talk: every sentence goes to the chosen AI.
    enum Mode { case commands, live, talk }
    private(set) var mode = Mode.commands
    var live: Bool { mode == .live }
    /// What the owner must do before the local link can start without Wi-Fi.
    private(set) var cellular: CellularStartup?
    private(set) var said = ""
    @ObservationIgnored private let link = GeminiLink()
    @ObservationIgnored private let liveMic = LiveMic()
    @ObservationIgnored private let speaker = LiveSpeaker()
    @ObservationIgnored private var liveTasks = [Task<Void, Never>]()
    @ObservationIgnored private var callQueue: AsyncStream<GeminiCall>.Continuation?
    @ObservationIgnored private var dropped = Set<String>()
    @ObservationIgnored private var handle: String?
    @ObservationIgnored private var modelIndex = 0
    @ObservationIgnored private var linkReady = false
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var reconnect: Task<Void, Never>?
    @ObservationIgnored private var freshTurn = true
    @ObservationIgnored private var ownerWords = [(at: Double, text: String)]()
    @ObservationIgnored private var lastAction = Date.distantPast
    private static let idleLimit = 600.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Start and stop

    func begin(_ model: ProbeModel, mode: Mode = .commands, confirmSwitch: @escaping @MainActor () async -> Bool) {
        guard state == .off, start == nil else { return }
        self.mode = mode
        said = ""
        state = .connecting
        heard = ""
        status = "Connecting to this iPhone…"
        self.model = model
        start = Task { [weak self] in
            guard let self else { return }
            defer { self.start = nil }
            do {
                guard await AVAudioApplication.requestRecordPermission() else {
                    throw GlideError("Allow the microphone for SkyPhone in Settings.")
                }
                self.recognizer = nil
                if mode != .live {
                    guard await Self.allowSpeech() else {
                        throw GlideError("Allow Speech Recognition for SkyPhone in Settings.")
                    }
                    self.recognizer = try Self.localRecognizer()
                }
                try await self.reach(model, confirmSwitch: confirmSwitch)
                try Task.checkCancellation()
                try self.open(model)
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                if self.state == .connecting { self.stop(cancelled ? "" : Self.explain(error)) }
                // Stop can also be tapped while connecting. Leave nothing open.
                if !model.closing, model.hasSession || model.discoveryActive { await model.stop() }
            }
        }
    }

    // iOS refuses the local link while cellular is the active network. It can
    // start offline and then keeps working once cellular data is back.
    private func reach(_ model: ProbeModel, confirmSwitch: @escaping @MainActor () async -> Bool) async throws {
        if try await model.resumeCellularLink() { return }
        guard await CellularStartup.Path.sample() == .cellular else {
            try await model.restorePhone(confirmSwitch: confirmSwitch)
            return
        }
        try await model.connectLocalVPN(confirmSwitch: confirmSwitch)
        try await wait(for: .pause)
        status = "Connecting to this iPhone…"
        try await model.restorePhone()
        if try await wait(for: .resume) == .cellular { model.allowCellularRestart() }
        // Data is back. Make sure the link survived the change.
        status = "Almost ready…"
        let deadline = now + 6
        while !model.readyToStream, now < deadline { try await Task.sleep(for: .milliseconds(200)) }
        guard model.readyToStream else { throw GlideError("The connection dropped when data came back. Tap Start sharing and try again.") }
    }

    @discardableResult
    private func wait(for step: CellularStartup) async throws -> CellularStartup.Path {
        cellular = step
        defer { cellular = nil }
        let deadline = now + 180
        while now < deadline {
            try Task.checkCancellation()
            // Control Center makes the app inactive. Continue once it's closed.
            if UIApplication.shared.applicationState == .active {
                let path = await CellularStartup.Path.sample()
                try Task.checkCancellation()
                if step.accepts(path) { return path }
            }
            try await Task.sleep(for: .milliseconds(600))
        }
        throw GlideError(step == .pause ? "Airplane Mode wasn’t turned on. Tap Start sharing to try again."
                                        : "Your internet didn’t come back. Turn off Airplane Mode and tap Start sharing.")
    }

    private static func explain(_ error: Error) -> String {
        if let error = error as? GlideError { return error.message }
        if let issue = error as? DiscoveryIssue { return issue.guidance }
        switch error as? GlideReconnectError {
        case .pairing, .choose: return "Pair this iPhone first. Open Settings in SkyPhone, then Phone control."
        case .tunnel: return "SkyPhone’s local VPN didn’t start. Tap Start and allow it."
        case .busy: return "Phone control is busy. Try again in a moment."
        default: return "SkyPhone couldn’t reach this iPhone. Turn on Wi-Fi or Airplane Mode, then tap Start again."
        }
    }

    private func open(_ model: ProbeModel) throws {
        guard model.readyToStream, let device = model.session else {
            throw GlideError("SkyPhone couldn’t read your screen. Try again.")
        }
        self.device = device
        // Mark the frame stream as in use so development probes stay idle.
        let (_, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        model.liveFrameSignal = signal
        let (stream, sink) = AsyncStream<SpeechUpdate>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.sink = sink
        updates = Task { [weak self] in
            for await update in stream {
                guard !Task.isCancelled else { return }
                self?.receive(update)
            }
        }
        try startAudio()
        observe()
        recording = true
        lastCommand = now
        lastAction = .distantPast
        quickFailures = 0
        listen()
        prepareApps()
        activity.start()
        activity.update(.sharing)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                self?.tick()
            }
        }
    }

    // Read the list of installed apps while SkyPhone is still on screen, so the
    // first "open" is quick. No app has this name, so nothing is launched.
    private func prepareApps() {
        state = .working
        status = "Getting your apps ready…"
        work = Task { [weak self] in
            guard let self else { return }
            _ = try? await self.launcher.openApp(.installedApp("skyphone app list check"), patience: .seconds(11)) { self.recording }
            self.work = nil
            guard self.recording else { return }
            if self.live { self.startLive(); return }
            self.state = .listening
            self.status = "Listening"
        }
    }

    func stop(_ reason: String = "") {
        guard state != .off else { return }
        let wasWorking = work != nil
        state = .off
        recording = false
        status = reason.isEmpty && cellular != nil ? "If Airplane Mode is on, turn it off." : reason
        start?.cancel()
        work?.cancel(); work = nil
        ticker?.cancel(); ticker = nil
        updates?.cancel(); updates = nil
        noteTimer?.cancel(); noteTimer = nil
        launcher.cancelLaunch()
        voice.stop()
        stopLive()
        talkingUntil = 0
        recent = []
        turn += 1
        sink?.finish(); sink = nil
        feed.use(nil)
        recognition?.cancel(); recognition = nil
        stopAudio()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        activity.end()
        guard let device else { return }
        self.device = nil
        model?.liveFrameSignal?.finish()
        model?.liveFrameSignal = nil
        guard let model, model.session?.id == device.id else { return }
        // On cellular, keep the link for a moment so a restart needs no Airplane Mode.
        if wasWorking || !model.parkCellularLink() { model.disconnectAfterLiveStop() }
    }

    func sceneChanged(background: Bool) {
        guard recording else {
            // Connecting needs the app on screen for permission prompts.
            if background && state == .connecting && cellular == nil { stop("Keep SkyPhone open until it says Listening.") }
            return
        }
        activity.setBackgrounded(background)
    }

    // MARK: Listening

    private nonisolated static func allowSpeech() async -> Bool {
        await withCheckedContinuation { reply in
            SFSpeechRecognizer.requestAuthorization { reply.resume(returning: $0 == .authorized) }
        }
    }

    // Never fall back to Apple's servers. Commands are English, so use an
    // English recognizer even when the phone uses another language.
    private static func localRecognizer() throws -> SFSpeechRecognizer {
        let current = Locale.current
        let locales = (current.language.languageCode?.identifier == "en" ? [current] : []) + [Locale(identifier: "en-US")]
        for locale in locales {
            if let found = SFSpeechRecognizer(locale: locale), found.supportsOnDeviceRecognition { return found }
        }
        throw GlideError("On-device English speech isn’t ready. Turn on Dictation in Settings → General → Keyboard, wait for the download, then try again.")
    }

    private func startAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
        try audio.setActive(true)
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw GlideError("No microphone available.") }
        node.installTap(onBus: 0, bufferSize: 2048, format: format, block: live ? LiveMic.tap(liveMic) : Self.tap(feed))
        do { try engine.start() } catch {
            node.removeTap(onBus: 0)
            throw GlideError("The microphone didn’t start. Close other apps that use it and try again.")
        }
        self.engine = engine
    }

    private func stopAudio() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    // Closures formed on the main actor can trap on the audio thread.
    private nonisolated static func tap(_ feed: SpeechFeed) -> AVAudioNodeTapBlock {
        { buffer, _ in feed.append(buffer) }
    }

    private nonisolated static func results(
        _ sink: AsyncStream<SpeechUpdate>.Continuation, turn: Int
    ) -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { result, error in
            sink.yield(SpeechUpdate(turn: turn, text: result?.bestTranscription.formattedString ?? "",
                                    ended: error != nil || result?.isFinal == true))
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: nil) { [weak self] note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.stop("Another app took the microphone. Tap Start to listen again.") }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: nil) { [weak self] note in
            // Only a new or lost device needs a new engine.
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  [AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue,
                   AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue].contains(reason) else { return }
            Task { @MainActor in self?.restartAudio() }
        })
    }

    private func restartAudio() {
        guard recording else { return }
        speaker.stop()
        stopAudio()
        do {
            try startAudio()
            listen()
        } catch { stop("The microphone changed and didn’t restart. Tap Start to listen again.") }
    }

    private func listen() {
        guard recording, now >= talkingUntil, let recognizer, let sink else { return }
        recognition?.cancel()
        turn += 1
        hearing = ""
        turnStarted = now
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = ["Sky", "SkyPhone", "scroll down", "scroll up", "go home", "go back",
                                     "swipe left", "swipe right", "stop listening"]
        feed.use(request)
        recognition = recognizer.recognitionTask(with: request, resultHandler: Self.results(sink, turn: turn))
    }

    private func receive(_ update: SpeechUpdate) {
        guard recording, update.turn == turn else { return }
        if !update.text.isEmpty, update.text != hearing {
            hearing = update.text
            changedAt = now
            quickFailures = 0
        }
        guard update.ended else { return }
        if !hearing.isEmpty { accept(hearing); return }
        // Silence ends a turn normally. Repeated instant failures are a fault.
        quickFailures = now - turnStarted < 2 ? quickFailures + 1 : 0
        guard quickFailures < 8 else {
            stop("Speech recognition stopped working. Tap Start to try again.")
            return
        }
        let ended = turn
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, self.recording, self.turn == ended else { return }
            self.listen()
        }
    }

    private func tick() {
        guard recording, let device else { return }
        guard let model, model.session?.id == device.id else {
            stop("Phone control disconnected. Tap Start to reconnect.")
            return
        }
        // Never listen to SkyPhone's own voice.
        if talkingUntil > 0 {
            guard now >= talkingUntil else { return }
            stopTalking()
        }
        if !hearing.isEmpty {
            // Steady background talk must not hold a command back forever.
            if now - changedAt > 1.1 || now - turnStarted > 60 { accept(hearing) }
        } else if now - turnStarted > 50 { listen() }
        if live {
            liveMic.silence(speaker.speaking && LiveSpeaker.audible)
            if speaker.speaking { lastCommand = now }
        }
        if work == nil, now - lastCommand > Self.idleLimit {
            stop("Stopped after 10 quiet minutes.")
        }
    }

    private func accept(_ text: String) {
        heard = text
        listen()
        var commands = FreeCommand.parse(text)
        // While sharing, anything that isn't a simple command is for the AI.
        if mode == .talk, commands.isEmpty, work == nil, text.split(separator: " ").count > 1 { commands = [.ask(text)] }
        if commands.contains(.end) { stop(); return }
        if commands.contains(.cancel) {
            work?.cancel()
            status = "Stopped. Listening"
            return
        }
        guard !commands.isEmpty else {
            // Ordinary conversation is ignored, but never leave a failed
            // command or a first try inside SkyPhone without an answer.
            guard work == nil else { return }
            if let hint = FreeCommand.hint(text) { show(.help, hint) }
            else if model?.backgrounded == false { status = "That isn’t a command. Try “open YouTube”." }
            return
        }
        lastCommand = now
        guard work == nil else {
            status = "Still working. Say “stop” to cancel."
            return
        }
        state = .working
        announced = false
        work = Task { [weak self] in
            guard let self else { return }
            do {
                for command in commands { try await self.perform(command) }
                if self.recording, !self.announced { self.status = "Done. Listening" }
            } catch {
                if self.recording, !Task.isCancelled, !(error is CancellationError) {
                    self.show(.help, (error as? GlideError)?.message ?? "That didn’t work. Try again.")
                }
            }
            self.work = nil
            if self.recording { self.state = .listening }
        }
    }

    private func show(_ kind: SessionNote.Kind, _ text: String) {
        status = text
        announced = true
        guard let note = SessionNote(kind, text) else { return }
        if kind == .help || kind == .reply { _ = activity.requestReply(note.preview) }
        else { activity.update(.feedback(note.preview)) }
        noteTimer?.cancel()
        noteTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, self.recording else { return }
            self.activity.update(.sharing)
        }
    }

    private func answer(_ text: String) {
        show(.reply, text)
        guard AISettings.shared.speaks else { return }
        talkingUntil = now + 45
        turn += 1
        hearing = ""
        feed.use(nil)
        recognition?.cancel(); recognition = nil
        voice.say(String(text.prefix(400))) { [weak self] in self?.stopTalking() }
    }

    private func stopTalking() {
        guard talkingUntil > 0 else { return }
        talkingUntil = 0
        voice.stop()
        listen()
    }

    // MARK: Acting

    private func usable(_ geometry: GlideScreenGeometry) -> Bool {
        guard recording, let device, let model, model.session?.id == device.id, model.inputReady,
              let frame = model.latestFrame else { return false }
        return frame.glideGeometry == geometry &&
            GlideControlState.captureIsFresh(frame.metadata.receivedAt, now: Date())
    }

    // Wait for a screen captured after the previous action settled.
    private func screen() async throws -> (RemoteDisplayFrame, GlideScreenGeometry) {
        let settled = lastAction.addingTimeInterval(0.6)
        let deadline = now + 5
        while now < deadline {
            try Task.checkCancellation()
            if let frame = model?.latestFrame, frame.metadata.receivedAt > settled,
               let geometry = frame.glideGeometry, usable(geometry) { return (frame, geometry) }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw GlideError("I can’t see the screen. Keep your iPhone unlocked.")
    }

    private func perform(_ command: FreeCommand) async throws {
        try Task.checkCancellation()
        guard let device, let model else { throw CancellationError() }
        // SkyPhone's own buttons are never a target.
        switch command {
        case .open, .home, .volumeUp, .volumeDown, .ask, .cancel, .end: break
        default:
            guard model.backgrounded else { throw GlideError("Open another app first. Say “open” and its name.") }
        }
        switch command {
        case .cancel, .end: return
        case .ask(let goal): try await plan(goal)
        case .open(let name): try await open(name)
        case .home: try await button(.home)
        case .volumeUp: try await button(.volumeUp)
        case .volumeDown: try await button(.volumeDown)
        case .back: try await gesture(.swipe(fromX: 0.004, fromY: 0.5, toX: 0.75, toY: 0.5, duration: 0.3))
        case .scroll(.up), .swipe(.down): try await gesture(.swipe(fromX: 0.5, fromY: 0.32, toX: 0.5, toY: 0.74, duration: 0.35))
        case .scroll, .swipe(.up): try await gesture(.swipe(fromX: 0.5, fromY: 0.74, toX: 0.5, toY: 0.32, duration: 0.35))
        case .swipe(.left): try await gesture(.swipe(fromX: 0.85, fromY: 0.5, toX: 0.15, toY: 0.5, duration: 0.3))
        case .swipe(.right): try await gesture(.swipe(fromX: 0.15, fromY: 0.5, toX: 0.85, toY: 0.5, duration: 0.3))
        case .returnKey: try await key(.return, on: device)
        case .backspace: try await key(.delete, on: device)
        case .type(let text): try await write(text, on: device)
        case .tap(let label, let position):
            switch try await tap(label, position) {
            case .one: break
            case .several(let count): throw GlideError("I see \(count) matches for “\(label)”. Say “tap first \(label)” or “tap second \(label)”.")
            case .none: throw GlideError("I can’t find “\(label)” on the screen.")
            }
        }
    }

    private func open(_ name: String) async throws {
        status = "Opening \(name)…"
        _ = try await screen()
        let inside = model?.backgrounded == false
        for candidate in FreeCommand.appNames(name) {
            var (opened, path) = try await launcher.openApp(.installedApp(candidate), patience: .seconds(11)) { recording }
            if !opened, path == .launchExpired {
                // The launcher was restarting after an app switch.
                _ = try await screen()
                (opened, path) = try await launcher.openApp(.installedApp(candidate), patience: .seconds(11)) { recording }
            }
            lastAction = Date()
            // A timed-out request may still have opened the app. Only leaving
            // SkyPhone proves it.
            if opened || (inside && path == .launchTimeout), try await leftForApp() { return }
            // Only a missing name is worth another spelling.
            if path != .appNotMatched { break }
        }
        try await search(name)
    }

    // Inside SkyPhone, success is visible: the app goes to the background.
    private func leftForApp() async throws -> Bool {
        let deadline = now + 2.5
        while model?.backgrounded == false, now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        lastAction = Date()
        return model?.backgrounded == true
    }

    // The way a person does it: Home Screen, swipe down, type, tap the result.
    private func search(_ name: String) async throws {
        guard let device else { throw CancellationError() }
        status = "Searching for \(name)…"
        try await button(.home)
        guard try await leftForApp() else { throw GlideError("I couldn’t leave SkyPhone. Go to the Home Screen and say it again.") }
        try await Task.sleep(for: .milliseconds(500))
        try await gesture(.swipe(fromX: 0.5, fromY: 0.3, toX: 0.5, toY: 0.77, duration: 0.3), settle: false)
        try await Task.sleep(for: .milliseconds(500))
        let spelling = FreeCommand.appNames(name)[0]
        try await write(spelling, on: device)
        try await Task.sleep(for: .milliseconds(700))
        let (frame, geometry) = try await screen()
        // Results sit above the keyboard. The typed text sits lower down.
        let results = try await ScreenReader.read(frame).filter { $0.y < 0.45 }
        guard case .one(let found) = LabelMatch.find(spelling, position: 1, in: results) else {
            try await button(.home)
            throw GlideError("I couldn’t find an app called “\(name)”.")
        }
        try await deliver(.tap(x: found.x, y: found.y), geometry)
    }

    private func button(_ button: DeviceButton) async throws {
        let (_, geometry) = try await screen()
        guard usable(geometry), let device else { throw GlideError("Touch control isn’t ready.") }
        try await device.command(.buttonTap(button))
        lastAction = Date()
    }

    private func gesture(_ action: PhoneAction, settle: Bool = true) async throws {
        let (_, geometry) = try await screen()
        try await deliver(action, geometry, settle: settle)
    }

    private func deliver(_ action: PhoneAction, _ geometry: GlideScreenGeometry, settle: Bool = true) async throws {
        guard let device else { throw CancellationError() }
        defer { lastAction = Date() }
        try await PhoneInputDelivery.deliver(action, settleVertical: settle, acknowledgesKeyRelease: true,
                                             contextIsValid: { self.usable(geometry) }, send: { event in
            let command = try geometry.command(for: event)
            if case .character = event {
                try await KeyRelease.send { try await device.command(command) }
            } else {
                try await device.command(command)
            }
        })
    }

    private func key(_ key: DeviceKey, on device: DeviceSession) async throws {
        let (_, geometry) = try await screen()
        guard usable(geometry) else { throw GlideError("Touch control isn’t ready.") }
        try await KeyRelease.send { try await device.command(.keyTap(key, modifiers: [])) }
        lastAction = Date()
    }

    private func write(_ text: String, on device: DeviceSession) async throws {
        guard LiveText.accepts(text) else { throw GlideError("I can’t type that text.") }
        let (_, geometry) = try await screen()
        guard LiveText.needsPaste(text) else {
            try await deliver(.typeText(text), geometry)
            return
        }
        try await PairedLauncher.withStagedText(text) {
            guard usable(geometry) else { throw GlideError("The screen changed before I could type.") }
            try await KeyRelease.send { try await device.command(.keyTap(.character("v"), modifiers: [.command])) }
        }
        lastAction = Date()
    }

    private func tap(_ label: String, _ position: Int?) async throws -> LabelMatch {
        let (frame, geometry) = try await screen()
        let match = LabelMatch.find(label, position: position, in: try await ScreenReader.read(frame))
        try Task.checkCancellation()
        if case .one(let found) = match { try await deliver(.tap(x: found.x, y: found.y), geometry) }
        return match
    }

    // MARK: Larger requests

    private func plan(_ goal: String) async throws {
        if let brain = AISettings.shared.brain { try await plan(goal, with: brain); return }
        if let problem = FreeBrain.problem { throw GlideError(problem) }
        var done = [String]()
        var last: FreeCommand?
        var misses = 0
        for _ in 0..<7 {
            status = "Thinking…"
            // SkyPhone's own screen has nothing to act on.
            var labels = [ScreenLabel]()
            if model?.backgrounded == true { 
                let (frame, _) = try await screen()
                labels = try await ScreenReader.read(frame)
            }
            let step: FreeStep
            do { step = try await FreeBrain.next(goal: goal, done: done, labels: labels) }
            catch is CancellationError { throw CancellationError() }
            catch { throw GlideError("Apple’s AI couldn’t answer right now. Try a simple command, like “open YouTube”.") }
            try Task.checkCancellation()
            guard let command = step.command else {
                show(.done, done.isEmpty ? "I’m not sure how to do that. Try one step at a time." : "Finished. Check the screen.")
                return
            }
            if command == last, case .scroll = command {} else if command == last {
                show(.help, "I got stuck. Tell me the next step.")
                return
            }
            last = command
            if case .tap(let label, _) = command {
                guard !LabelMatch.needsOwner(label) else {
                    show(.help, "Say “tap \(label)” yourself if you want that.")
                    return
                }
                status = "Tapping \(label)…"
                let match = try await tap(label, nil)
                if case .one = match { done.append("tapped \(label)") }
                else {
                    misses += 1
                    guard misses < 3 else { show(.help, "I couldn’t find the right button. Tell me the next step."); return }
                    done.append("could not tap \(label), choose something else")
                }
            } else {
                try await perform(command)
                switch command {
                case .open(let name): done.append("opened \(name)")
                case .type(let text): done.append("typed \(text)")
                case .scroll(let direction): done.append("scrolled \(direction.rawValue)")
                case .home: done.append("went to the Home Screen")
                default: done.append("went back")
                }
            }
        }
        show(.help, "That’s as far as I can go. Tell me the next step.")
    }

    private func plan(_ goal: String, with brain: CloudBrain) async throws {
        var done = [String]()
        var last: CloudAction?
        var repeats = 0, mistakes = 0
        func remember(_ outcome: String) {
            recent.append("owner: \(goal.prefix(120)) / you: \(outcome.prefix(160))")
            recent = Array(recent.suffix(4))
        }
        for _ in 0..<14 {
            var labels = [ScreenLabel]()
            var picture: Data?
            // Never send SkyPhone's own screen.
            if model?.backgrounded == true {
                status = "Looking at your screen…"
                let (frame, _) = try await screen()
                labels = Array(try await ScreenReader.read(frame).prefix(120))
                picture = await CloudBrain.picture(frame)
                guard picture != nil else { throw GlideError("I couldn’t read your screen.") }
            }
            status = "Thinking…"
            let reply = try await brain.next(goal: goal, done: done, recent: recent, labels: labels, picture: picture)
            try Task.checkCancellation()
            guard let action = CloudAction.parse(reply, labels: labels) else {
                mistakes += 1
                guard mistakes < 3 else { throw GlideError("The AI’s answer didn’t make sense. Try again, or pick another model.") }
                done.append("your last reply was not valid, reply with one JSON object")
                continue
            }
            repeats = action == last ? repeats + 1 : 0
            last = action
            guard repeats < 3 else { answer("I got stuck. Tell me the next step."); return }
            switch action {
            case .say(let text):
                remember(text)
                answer(text)
                return
            case .done(let text):
                remember(text.isEmpty ? "finished" : text)
                answer(text.isEmpty ? "Done." : text)
                return
            case .tapLabel(let label):
                guard !LabelMatch.needsOwner(label.text) else {
                    answer("Say “tap \(label.text)” if you want that.")
                    return
                }
                status = "Tapping \(label.text)…"
                // The model takes a moment. Tap only if the text is still there.
                let (frame, geometry) = try await screen()
                let current = try await ScreenReader.read(frame).first {
                    LabelMatch.plain($0.text) == LabelMatch.plain(label.text) && abs($0.x - label.x) < 0.06 && abs($0.y - label.y) < 0.04
                }
                if let current {
                    try await deliver(.tap(x: current.x, y: current.y), geometry)
                    done.append("tapped “\(label.text.prefix(40))”")
                } else { done.append("“\(label.text.prefix(40))” moved before the tap, look again") }
            case .tapPoint(let x, let y):
                if let label = CloudAction.risky(x: x, y: y, labels: labels) {
                    answer("Say “tap \(label.text)” if you want that.")
                    return
                }
                guard model?.backgrounded == true else { done.append("open an app first"); continue }
                status = "Tapping…"
                let (_, geometry) = try await screen()
                try await deliver(.tap(x: x, y: y), geometry)
                done.append("tapped the point \(Int(x * 1000)),\(Int(y * 1000))")
            case .run(let command):
                if case .returnKey = command, !CloudAction.canSubmit(labels) {
                    answer("Say “press enter” if you want me to send it.")
                    return
                }
                do { try await perform(command) }
                catch let error as GlideError {
                    done.append("that failed: \(error.message)")
                    mistakes += 1
                    guard mistakes < 3 else { throw error }
                    continue
                }
                switch command {
                case .open(let name): done.append("opened \(name)")
                case .type(let text): done.append("typed “\(text.prefix(60))”")
                case .scroll(let direction): done.append("scrolled \(direction.rawValue)")
                case .swipe(let direction): done.append("swiped \(direction.rawValue)")
                case .returnKey: done.append("pressed enter")
                case .home: done.append("went to the Home Screen")
                default: done.append("went back")
                }
            }
        }
        answer("That’s as far as I can go. Tell me the next step.")
    }

    // MARK: Gemini Live

    private func startLive() {
        status = "Connecting to Gemini…"
        modelIndex = 0
        retries = 0
        handle = nil
        ownerWords = []
        dropped = []
        let (sound, soundSink) = AsyncStream<(Data, Int)>.makeStream(bufferingPolicy: .bufferingNewest(20))
        liveMic.start(soundSink)
        let (calls, callSink) = AsyncStream<GeminiCall>.makeStream()
        callQueue = callSink
        liveTasks = [
            Task { [weak self] in
                for await (pcm, rate) in sound {
                    guard let self, !Task.isCancelled else { return }
                    if self.linkReady, let message = try? GeminiWire.audio(pcm, rate: rate) { self.link.send(message) }
                }
            },
            Task { [weak self] in
                var last = Date.distantPast
                while !Task.isCancelled {
                    if let self, let sent = await self.sendPicture(after: last) { last = sent }
                    do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
                }
            },
            Task { [weak self] in
                for await call in calls {
                    guard let self, !Task.isCancelled else { return }
                    await self.answer(call)
                }
            },
        ]
        connect()
    }

    private func stopLive() {
        linkReady = false
        reconnect?.cancel(); reconnect = nil
        link.close()
        liveMic.stop()
        speaker.stop()
        callQueue?.finish(); callQueue = nil
        for task in liveTasks { task.cancel() }
        liveTasks = []
        handle = nil
        ownerWords = []
    }

    private func connect() {
        guard recording, live else { return }
        guard let key = AISettings.shared.liveKey else { stop("Add your Gemini key first. Tap AI."); return }
        linkReady = false
        do {
            let setup = try GeminiWire.setup(model: GeminiWire.models[modelIndex], handle: handle)
            try link.open(key: key, setup: setup, event: { [weak self] in self?.receive($0) },
                          ended: { [weak self] in self?.linkEnded($0) })
        } catch { stop("Couldn’t connect to Gemini. Try again.") }
    }

    private func linkEnded(_ ending: GeminiLink.Ending) {
        guard recording, live else { return }
        let wasReady = linkReady
        linkReady = false
        speaker.hush()
        if wasReady { retries = 0 }
        if case .closed(let reason) = ending {
            let plain = reason.lowercased()
            if plain.contains("api key") || plain.contains("api_key") || plain.contains("permission") {
                stop("Gemini didn’t accept your key. Check it under AI."); return
            }
            if plain.contains("quota") || plain.contains("exhausted") || plain.contains("rate limit") {
                stop("You reached Gemini’s free limit. Wait a bit and try again."); return
            }
            if !wasReady {
                // An expired session handle, or a model that is no longer offered.
                if handle != nil { handle = nil }
                else if modelIndex + 1 < GeminiWire.models.count { modelIndex += 1 }
                else {
                    let detail = SkydiveAccessDenied.reason(in: ["detail": reason]).map { String($0.prefix(160)) } ?? ""
                    stop("Gemini Live didn’t start. " + detail); return
                }
                connect()
                return
            }
        }
        retries += 1
        guard retries <= 5 else { stop("The connection to Gemini was lost. Check your internet and tap Start Live."); return }
        status = "Reconnecting to Gemini…"
        let delay = Double(retries)
        reconnect?.cancel()
        reconnect = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.connect()
        }
    }

    private func receive(_ event: GeminiEvent) {
        guard recording, live else { return }
        switch event {
        case .ready:
            linkReady = true
            state = .listening
            status = "Live. Just talk."
            activity.update(.sharing)
        case .audio(let pcm):
            speaker.play(pcm)
            liveMic.silence(LiveSpeaker.audible)
        case .heard(let text):
            lastCommand = now
            if freshTurn { heard = ""; said = ""; freshTurn = false }
            heard = String((heard + text).suffix(400))
            ownerWords.append((now, text))
            ownerWords.removeAll { now - $0.at > 45 }
            if FreeCommand.parse(heard) == [.end] { stop() }
        case .said(let text): said = String((said + text).suffix(600))
        case .interrupted: speaker.hush()
        case .turnDone: freshTurn = true
        case .calls(let calls):
            lastCommand = now
            for call in calls { callQueue?.yield(call) }
        case .cancelled(let ids): dropped.formUnion(ids)
        case .resume(let next): handle = next
        case .closingSoon:
            // Google ends each connection after about ten minutes.
            link.close()
            connect()
        }
    }

    // SkyPhone's own screen is never sent.
    private func sendPicture(after last: Date) async -> Date? {
        guard recording, live, linkReady, let model, model.backgrounded, model.session?.id == device?.id,
              let frame = model.latestFrame, frame.metadata.receivedAt > last,
              GlideControlState.captureIsFresh(frame.metadata.receivedAt, now: Date()),
              let jpeg = await CloudBrain.picture(frame), recording, linkReady, model.backgrounded,
              let message = try? GeminiWire.picture(jpeg) else { return nil }
        link.send(message)
        return frame.metadata.receivedAt
    }

    private func answer(_ call: GeminiCall) async {
        guard recording, live, !dropped.contains(call.id) else { return }
        state = .working
        var ok = true, message = "done"
        do { message = try await run(call) }
        catch {
            ok = false
            message = (error as? GlideError)?.message ?? "That didn’t work. The screen may have changed."
        }
        guard recording, live else { return }
        // Let Gemini see the outcome before it continues.
        if model?.backgrounded == true, (try? await screen()) != nil { _ = await sendPicture(after: .distantPast) }
        guard recording, live else { return }
        state = .listening
        status = "Live. Just talk."
        guard !dropped.contains(call.id), let reply = try? GeminiWire.result(call, ok: ok, message) else { return }
        link.send(reply)
    }

    private func run(_ call: GeminiCall) async throws -> String {
        switch call.name {
        case "open_app":
            guard !call.text.isEmpty, call.text.utf8.count <= 80 else { throw GlideError("Give the app’s name.") }
            try await open(call.text)
            return "\(call.text) is open"
        case "go_home": try await perform(.home); return "on the Home Screen"
        case "go_back": try await perform(.back); return "went back"
        case "scroll":
            switch call.text {
            case "up": try await perform(.scroll(.up))
            case "left": try await perform(.swipe(.right))
            case "right": try await perform(.swipe(.left))
            default: try await perform(.scroll(.down))
            }
            return "scrolled"
        case "type_text":
            guard !call.text.isEmpty else { throw GlideError("Nothing to type.") }
            status = "Typing…"
            try await perform(.type(call.text))
            return "typed"
        case "press_enter":
            guard model?.backgrounded == true else { throw GlideError("Open an app first.") }
            let labels = try await ScreenReader.read(try await screen().0)
            let words = Set(LabelMatch.plain(ownerSaid).split(separator: " ").map(String.init))
            guard CloudAction.canSubmit(labels) || !words.isDisjoint(with: ["enter", "send", "search", "return", "submit"]) else {
                throw GlideError("This could send something. Ask the owner to say “press enter”.")
            }
            try await perform(.returnKey)
            return "pressed Return"
        case "tap":
            guard model?.backgrounded == true else { throw GlideError("SkyPhone is on screen. Open an app first.") }
            let (frame, geometry) = try await screen()
            let labels = try await ScreenReader.read(frame)
            let found = GeminiWire.target(call, in: labels)
            guard let point = found.map({ (x: $0.x, y: $0.y) }) ?? GeminiWire.point(call) else {
                throw GlideError("That isn’t on the screen. Look again.")
            }
            let beside = found ?? CloudAction.risky(x: point.x, y: point.y, labels: labels)
            // Check the model's own words too, in case the text wasn't readable.
            for name in [beside?.text, call.text].compactMap({ $0 }) {
                switch GeminiWire.permission(for: name, ownerSaid: ownerSaid) {
                case .fine: break
                case .askOwner: throw GlideError("Ask the owner first. They must say “\(name.prefix(40))”.")
                case .byHand: throw GlideError("You can’t press “\(name.prefix(40))”. Ask the owner to press it by hand.")
                }
            }
            status = found.map { "Tapping \($0.text.prefix(40))…" } ?? "Tapping…"
            try await deliver(.tap(x: point.x, y: point.y), geometry)
            return "tapped"
        default: throw GlideError("Unknown tool.")
        }
    }

    private var ownerSaid: String { ownerWords.map { $0.text }.joined() }
}
