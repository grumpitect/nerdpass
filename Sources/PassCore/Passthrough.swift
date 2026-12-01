import Foundation

/// Plays one input's sound through one of the Mac's outputs. The app's backend uses AVFoundation; tests use a fake.
public protocol PassBackend: AnyObject {
    /// Starts playing the input with this ID to this output (nil: the Mac's default output) at this amplitude
    /// (0 to 1), replacing anything already playing.
    func start(inputID: String, outputID: String?, amplitude: Float) throws
    func stop()
    func setAmplitude(_ amplitude: Float)
}

public enum FlowState: Equatable {
    case stopped
    case flowing(AudioInput)
    /// The user wants sound, but the input (this name) is not connected; `lost` when it was playing and got
    /// unplugged or switched off. It starts by itself when the input is back.
    case waiting(String, lost: Bool = false)
    /// The sound stopped or couldn't start (the message says why). Unless it can't be fixed by trying again (no
    /// access to audio input), Nerdpass keeps retrying, and says so in the message.
    case failed(String)

    public var isOn: Bool { if case .stopped = self { return false }; return true }
}

/// Start, stop, pick an input and an output, set the volume, and follow devices coming and going.
public final class Passthrough {
    private let backend: PassBackend
    private let settings: PassSettings
    public private(set) var state: FlowState = .stopped
    public private(set) var inputs: [AudioInput] = []
    public private(set) var outputs: [AudioOutput] = []
    /// Muted with Shift+Mute: silent, with the volume kept for unmuting. Any volume change unmutes.
    public private(set) var muted = false
    /// The output the sound is playing to right now (nil: the default output).
    private var activeOutputID: String?
    /// Called after every change of state, inputs or volume.
    public var onChange: (() -> Void)?
    /// Whether the user wants sound: set by start, picking an input and always on at launch, cleared only by stop.
    /// While it is set, Nerdpass recovers by itself from the input disappearing or the audio failing.
    public private(set) var wantsSound = false
    /// Retries after a failure, and when the next one is due (seconds after the previous).
    private var retries = 0
    private var retryToken = 0
    /// Runs `action` after `delay` seconds (the main queue in the app; tests run it by hand).
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void

    public init(backend: PassBackend, settings: PassSettings,
                schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                }) {
        self.backend = backend
        self.settings = settings
        self.schedule = schedule
    }

    /// The wait before each retry after a failure: 2, 4, 8 seconds, then every 15.
    public static func retryDelay(after retries: Int) -> TimeInterval {
        min(15, 2 * pow(2, Double(min(retries, 3))))
    }

    public var volumePercent: Int { settings.volumePercent }
    /// The input Nerdpass plays (or would play): the picked one if connected, else a capture card if none is picked.
    public var selected: AudioInput? {
        chooseInput(from: inputs, savedID: settings.inputID, savedName: settings.inputName)
    }
    /// The picked input's name, connected or not.
    public var selectedName: String? { selected?.name ?? settings.inputName }
    /// The output Nerdpass plays to: the picked one if connected, else nil (the Mac's default output).
    public var selectedOutput: AudioOutput? {
        chooseOutput(from: outputs, savedID: settings.outputID, savedName: settings.outputName)
    }

    public func start() {
        wantsSound = true
        retries = 0
        attempt()
    }

    public func stop() {
        wantsSound = false
        retryToken += 1                                   // cancels a pending retry
        backend.stop()
        state = .stopped
        onChange?()
    }

    public func toggle() { state.isOn ? stop() : start() }

    /// At quit.
    public func shutdown() { backend.stop() }

    /// At launch: starts the sound when always on is set.
    public func launch() { if settings.alwaysOn { start() } }

    public var look: Look { settings.look }
    public func setLook(_ look: Look) {
        settings.look = look
        onChange?()
    }

    public var alwaysOn: Bool { settings.alwaysOn }
    public func setAlwaysOn(_ on: Bool) {
        settings.alwaysOn = on
        onChange?()
    }

    /// Picks an input and starts passing it through.
    public func select(_ input: AudioInput) {
        settings.inputID = input.id
        settings.inputName = input.name
        start()
    }

    /// Picks where the sound goes (nil: the Mac's default output). Playing sound moves there right away.
    public func selectOutput(_ output: AudioOutput?) {
        settings.outputID = output?.id
        settings.outputName = output?.name
        if case .flowing = state { attempt() } else { onChange?() }
    }

    /// The outputs the Mac sees now. When the picked output disappears the sound moves to the default output,
    /// and it moves back when the picked output returns.
    public func updateOutputs(_ list: [AudioOutput]) {
        outputs = list
        if case .flowing = state, selectedOutput?.id != activeOutputID { attempt(); return }
        onChange?()
    }

    /// The Mac's default output changed (in Sound settings or Control Center). Sound playing to the default output
    /// follows it there.
    public func defaultOutputChanged() {
        if case .flowing = state, activeOutputID == nil { attempt() }
    }

    public func setVolume(_ percent: Int) {
        settings.volumePercent = percent
        muted = false
        backend.setAmplitude(currentAmplitude)
        onChange?()
    }

    public func toggleMute() {
        muted.toggle()
        backend.setAmplitude(currentAmplitude)
        onChange?()
    }

    /// Shift + a volume key: up and down step the volume (unmuting), mute toggles mute.
    public func handle(_ key: VolumeKey) {
        if key == .mute { toggleMute() } else { setVolume(steppedVolume(settings.volumePercent, key)) }
    }

    public var volumeKeys: Bool { settings.volumeKeys }
    public func setVolumeKeys(_ on: Bool) {
        settings.volumeKeys = on
        onChange?()
    }

    private var currentAmplitude: Float { muted ? 0 : amplitude(percent: settings.volumePercent) }

    /// The inputs the Mac sees now. When the playing input disappears Nerdpass waits for it, and when a waited-for
    /// input (or, with nothing picked yet, a capture card) appears it starts. After a failure, a change in the inputs
    /// is also a good moment to try again (the card was replugged or woke up).
    public func updateInputs(_ list: [AudioInput]) {
        inputs = list
        switch state {
        case let .flowing(input) where !list.contains(input):
            backend.stop()
            state = .waiting(settings.inputName ?? input.name, lost: true)
        case .waiting:
            attempt()
            return
        case .failed where wantsSound && retrying:
            attempt()
            return
        default: break
        }
        onChange?()
    }

    /// The sound stopped by itself (the capture session reported an error, typically because the card was
    /// unplugged). If the input is gone, Nerdpass waits for it; otherwise it shows the error and retries.
    public func interrupted(_ message: String) {
        backend.stop()
        guard wantsSound else { state = .stopped; onChange?(); return }
        if selected == nil || inputs.isEmpty {
            state = .waiting(settings.inputName ?? "a capture card", lost: true)
            onChange?()
        } else {
            failAndRetry(message)
        }
    }

    /// Records that starting is impossible for a reason trying again can't fix (no access to audio input).
    public func fail(_ message: String) {
        backend.stop()
        retrying = false
        retryToken += 1
        state = .failed(message)
        onChange?()
    }

    /// Whether the current failure is being retried.
    private var retrying = false

    private func failAndRetry(_ message: String) {
        retrying = true
        state = .failed("\(message), retrying…")
        onChange?()
        retryToken += 1
        let token = retryToken
        schedule(Self.retryDelay(after: retries)) { [weak self] in
            guard let self, token == self.retryToken, self.wantsSound, case .failed = self.state else { return }
            self.retries += 1
            self.attempt()
        }
    }

    private func attempt() {
        guard let input = selected else {
            backend.stop()
            let lost: Bool
            if case let .waiting(_, wasLost) = state { lost = wasLost } else if case .failed = state { lost = true } else { lost = false }
            state = .waiting(settings.inputName ?? "a capture card", lost: lost)
            onChange?()
            return
        }
        do {
            let output = selectedOutput?.id
            try backend.start(inputID: input.id, outputID: output, amplitude: currentAmplitude)
            activeOutputID = output
            settings.inputID = input.id
            settings.inputName = input.name
            state = .flowing(input)
            retries = 0
            retrying = false
        } catch {
            failAndRetry("can't open \(input.name): \(error.localizedDescription)")
            return
        }
        onChange?()
    }
}

/// The status line (the menu bar icon's tooltip). `output` is where the sound goes (nil: the default output).
public func statusLine(_ state: FlowState, output: String? = nil) -> String {
    switch state {
    case .stopped: return "stopped"
    case let .flowing(input): return "\(input.name) → \(output ?? "speakers")"
    case let .waiting(name, lost): return lost ? "\(name) disconnected" : "waiting for \(name)…"
    case let .failed(message): return message
    }
}
