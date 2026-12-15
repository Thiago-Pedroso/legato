import CoreAudio
import FluidAudio
import Foundation
import LegatoCore

/// Captures the microphone and hands back 16 kHz mono samples. All the audio work happens on a
/// queue of its own, so neither the key press nor the screen ever waits for a microphone to open.
final class Recorder {
    /// How a recording ended.
    struct Ending {
        var samples: [Float]
        /// Why the microphone could not be opened or reopened, if it could not.
        var error: Error?
        /// The microphone was open for over a second and sent nothing.
        var silent = false
        var stats = Stats()
    }

    /// How the microphone behaved, for the diagnostics log.
    struct Stats {
        var device: String?
        var rate: Double = 0
        /// Seconds from `start` to the first sample that was not silence. Nil if none came.
        var soundDelay: Double?
        /// Seconds recorded after the key came up, while the speaker was finishing a word.
        var tail: Double = 0
        var reopenings = 0
    }

    /// Loudness from 0 to 1, delivered on the main thread while recording.
    var onLevel: ((CGFloat) -> Void)?
    /// The microphone failed while recording, delivered on the main thread. Call `stop` to get
    /// what was captured before it did, and the error.
    var onFailure: ((Error) -> Void)?

    /// Main thread only, like `start` and `stop`.
    private(set) var isRecording = false
    private var generation = 0

    private let queue = DispatchQueue(label: "Legato recorder", qos: .userInteractive)
    // Owned by `queue`.
    private var input: InputUnit?
    private var reopenings = 0
    private var openGeneration = 0
    private var failure: Error?
    private var openedAt: CFAbsoluteTime?
    private var startedAt: CFAbsoluteTime = 0
    private var device: String?
    // Shared with the audio thread, under `lock`.
    private let lock = NSLock()
    private var captured: [Float] = []
    private var rate: Double = 0
    /// Loudness of each tenth of a second, in dBFS, to tell speech from the room.
    private var levels: [Float] = []
    /// The tenth of a second being measured: the microphone sends about a hundredth at a time.
    private var pendingEnergy: Float = 0
    private var pendingFrames = 0
    private var firstSoundAt: CFAbsoluteTime?
    /// Which opening of the microphone is current. Samples from one being closed must not land in the next.
    private var opening = 0
    /// Audio from before the microphone changed format, already at 16 kHz.
    private var earlier: [Float] = []
    /// When the work running on `queue` began, nil while it is idle.
    private var busySince: CFAbsoluteTime?

    /// Starts recording from the device `choose` names, or from the system's default input when
    /// it names none. `choose` runs off the main thread: asking Core Audio about devices is slow.
    /// Returns at once; if the microphone cannot be opened, `onFailure` says so.
    func start(device choose: @escaping () -> AudioDeviceID? = { nil }) {
        isRecording = true
        generation += 1
        let generation = self.generation
        let pressed = CFAbsoluteTimeGetCurrent()
        onQueue { [self] in
            lock.withLock {
                captured = []
                earlier = []
                levels = []
                firstSoundAt = nil
            }
            startedAt = pressed
            self.device = nil
            reopenings = 0
            openGeneration = generation
            failure = nil
            openedAt = nil
            do {
                try open(choose())
            } catch {
                fail(error)
            }
        }
    }

    /// Stops, and hands what was captured, resampled for the speech engines, to `done` on the
    /// main thread. Waiting for a microphone that is still opening happens off the main thread.
    /// With `tail`, a speaker still mid-word when the key came up is heard to the end of it.
    func stop(tail: Bool = true, _ done: @escaping (Ending) -> Void) {
        guard isRecording else { return done(Ending(samples: [])) }
        isRecording = false
        generation += 1
        onQueue { [self] in
            let tailed = tail ? finishWord() : 0
            close()
            let (segment, rate, earlier, firstSound) = lock.withLock { () -> ([Float], Double, [Float], CFAbsoluteTime?) in
                defer {
                    captured = []
                    self.earlier = []
                    levels = []
                }
                return (captured, self.rate, self.earlier, firstSoundAt)
            }
            var ending = Ending(samples: earlier + Self.resample(segment, from: rate), error: failure)
            ending.silent = ending.samples.isEmpty && failure == nil
                && openedAt.map { CFAbsoluteTimeGetCurrent() - $0 > 1 } == true
            ending.stats = Stats(
                device: device, rate: rate, soundDelay: firstSound.map { $0 - startedAt }, tail: tailed,
                reopenings: reopenings)
            failure = nil
            openedAt = nil
            DispatchQueue.main.async { done(ending) }
        }
    }

    /// Keeps recording while the sound stays at speech level, up to `SpeechEdge.longestTail`.
    /// Returns how long it waited. A recording that ends in silence does not wait at all.
    private func finishWord() -> Double {
        guard input != nil else { return 0 }
        let start = CFAbsoluteTimeGetCurrent()
        let (initial, count, speaking) = lock.withLock { () -> (Float, Int, Bool) in
            let threshold = SpeechEdge.threshold(levels: levels)
            return (threshold, levels.count, SpeechEdge.speaking(levels, above: threshold))
        }
        guard speaking else { return 0 }
        var (threshold, seen) = (initial, count)
        while CFAbsoluteTimeGetCurrent() - start < SpeechEdge.longestTail {
            usleep(10_000)
            let (count, still) = lock.withLock { (levels.count, SpeechEdge.speaking(levels, above: threshold)) }
            guard count > seen else { continue }
            seen = count
            if !still { break }
            // A rising floor, as when the room gets louder, must not keep the recording open.
            threshold = max(threshold, lock.withLock { SpeechEdge.threshold(levels: levels) })
        }
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// How long the queue has been on one piece of work, from any thread. Core Audio can hang while
    /// it opens the microphone, and every recording after that would wait behind it.
    var busyFor: TimeInterval {
        lock.withLock { busySince.map { CFAbsoluteTimeGetCurrent() - $0 } ?? 0 }
    }

    private func onQueue(_ work: @escaping () -> Void) {
        queue.async { [self] in
            lock.withLock { busySince = CFAbsoluteTimeGetCurrent() }
            work()
            lock.withLock { busySince = nil }
        }
    }

    // MARK: On the queue

    private func open(_ chosen: AudioDeviceID?) throws {
        // Without a choice, the default microphone of the moment: a default that changes later, as
        // when a headset connects, does not interrupt the dictation.
        guard let device = chosen ?? AudioDevices.defaultInput else { throw InputUnit.noMicrophone }
        let opening = lock.withLock { () -> Int in
            self.opening += 1
            return self.opening
        }
        // A Bluetooth headset can change its rate as its microphone opens, and a microphone can be
        // unplugged mid-dictation. Either way it has to be reopened.
        let input = try InputUnit(
            device: device, onSamples: { [weak self] samples in self?.receive(samples, opening: opening) },
            onChange: { [weak self] in self?.onQueue { self?.reopen() } })
        lock.withLock {
            rate = input.rate
            pendingEnergy = 0
            pendingFrames = 0
        }
        try input.start()
        self.input = input
        if openedAt == nil { openedAt = CFAbsoluteTimeGetCurrent() }
        self.device = AudioDevices.name(of: device)
    }

    private func reopen() {
        guard let input, reopenings < 3 else { return }
        let present = AudioDevices.inputs().contains { $0.id == input.device }
        if present, input.isRunning, input.currentRate == input.rate { return }
        reopenings += 1
        close()
        let segment = lock.withLock { () -> [Float] in
            defer { captured = [] }
            return captured
        }
        let converted = Self.resample(segment, from: input.rate)
        lock.withLock { earlier += converted }
        // A microphone that went away hands over to the default one.
        do {
            try open(present ? input.device : nil)
        } catch {
            fail(error)
        }
    }

    private func close() {
        guard let input else { return }
        lock.withLock { opening += 1 }
        input.stop()
        self.input = nil
    }

    /// Keeps the error for `stop`, and tells the controller if the recording is still on.
    private func fail(_ error: Error) {
        failure = error
        let generation = openGeneration
        DispatchQueue.main.async { [self] in
            guard generation == self.generation, isRecording else { return }
            onFailure?(error)
        }
    }

    private static func resample(_ samples: [Float], from rate: Double) -> [Float] {
        if samples.isEmpty || rate == Double(WAV.sampleRate) { return samples }
        return (try? AudioConverter().resample(samples, from: rate)) ?? []
    }

    // MARK: On the audio thread

    private func receive(_ samples: UnsafeBufferPointer<Float>, opening: Int) {
        var energy: Float = 0
        for sample in samples { energy += sample * sample }
        let decibels = lock.withLock { () -> Float? in
            guard opening == self.opening else { return nil }
            captured.append(contentsOf: samples)
            // A microphone waking up, as a Bluetooth headset does, sends pure zeros at first.
            if firstSoundAt == nil, energy > 0 { firstSoundAt = CFAbsoluteTimeGetCurrent() }
            pendingEnergy += energy
            pendingFrames += samples.count
            guard Double(pendingFrames) >= rate / 10 else { return nil }
            let decibels = 10 * log10(max(pendingEnergy / Float(pendingFrames), 1e-10))
            levels.append(decibels)
            pendingEnergy = 0
            pendingFrames = 0
            return decibels
        }
        guard let decibels else { return }
        let level = CGFloat(max(0, min(1, (decibels + 52) / 40)))
        DispatchQueue.main.async { self.onLevel?(level) }
    }
}
