import Foundation
import AVFoundation

/// Priority of a spoken message. Higher priorities are spoken first and (for `.urgentHazard`)
/// may interrupt speech that is already playing.
enum SpeechPriority: Int, Comparable {
    case status = 0        // "Searching for ...", prompts
    case navigation = 1    // turn-by-turn steps, reroute notices
    case hazard = 2        // obstacle / social guidance
    case urgentHazard = 3  // imminent obstacle, blocked path

    static func < (lhs: SpeechPriority, rhs: SpeechPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The single speaker for the whole app (hazard cues from `NavigationArbiter` and turn-by-turn
/// steps from `RouteManager`), so two voices never talk over each other.
///
/// It never touches the Meta glasses session. It only plays audio through the phone's current
/// output route (the glasses' speakers if they are the active Bluetooth output).
///
/// All methods must be called on the main thread.
final class GuidanceSpeaker: NSObject, AVSpeechSynthesizerDelegate {

    static let shared = GuidanceSpeaker()

    /// Set to false to leave the app's AVAudioSession completely untouched
    /// (first thing to try if audio routing ever misbehaves with the glasses).
    static let configuresAudioSession = true

    /// RouteManager sets this while the microphone is recording a destination, so the speaker
    /// does not switch the audio session category underneath the speech recognizer.
    var suspendSessionChanges: Bool = false

    private struct Item {
        let text: String
        let priority: SpeechPriority
        let rate: Float
        let enqueuedAt: TimeInterval
        let completion: (() -> Void)?
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [Item] = []
    private var current: Item?
    private var beepPlayer: AVAudioPlayer?

    // Hazard-cue debounce state (see `update(cue:enabled:)`)
    private var pendingKey: String?
    private var pendingFrames: Int = 0
    private var lastSpokenKey: String?
    private var lastSpokenAt: TimeInterval = 0
    private var clearSince: TimeInterval?

    private let confirmFrames: Int = 2
    private let minGapSeconds: TimeInterval = 1.2
    private let repeatSeconds: TimeInterval = 6.0
    private let rearmAfterClearSeconds: TimeInterval = 1.0
    private let staleHazardSeconds: TimeInterval = 2.5

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - General speech API

    /// Queue a message. `completion` runs when this message has finished (or was cancelled).
    func say(_ text: String, priority: SpeechPriority = .navigation, rate: Float? = nil, completion: (() -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion?(); return }
        if queue.contains(where: { $0.text == trimmed }) { return }

        let item = Item(
            text: trimmed,
            priority: priority,
            rate: rate ?? (priority >= .urgentHazard ? 0.54 : 0.50),
            enqueuedAt: Date().timeIntervalSince1970,
            completion: completion
        )
        queue.append(item)

        if priority == .urgentHazard, let cur = current, cur.priority < .urgentHazard {
            synthesizer.stopSpeaking(at: .immediate)   // didCancel -> finishCurrent -> pump
        } else {
            pump()
        }
    }

    /// Stop everything (used when the live session is stopped).
    func stopAll() {
        let pending = queue
        queue.removeAll()
        pending.forEach { $0.completion?() }
        pendingKey = nil
        pendingFrames = 0
        lastSpokenKey = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
    }

    /// Short confirmation beep (synthesized in memory, no audio asset needed).
    func playBeep(completion: (() -> Void)? = nil) {
        if beepPlayer == nil { beepPlayer = GuidanceSpeaker.makeBeepPlayer() }
        beepPlayer?.currentTime = 0
        beepPlayer?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { completion?() }
    }

    /// Put the audio session back to plain spoken-audio playback (after voice recognition).
    func restorePlaybackSession() {
        guard GuidanceSpeaker.configuresAudioSession else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    }

    // MARK: - Hazard cues (from NavigationArbiter)

    /// Call once per processed frame with the current cue (nil when no intervention is needed).
    /// A cue must persist `confirmFrames` frames, the same situation is repeated at most every
    /// `repeatSeconds` (or the cue's own interval), and silence is kept when the corridor is clear.
    func update(cue: GuidanceCue?, enabled: Bool) {
        let now = Date().timeIntervalSince1970

        guard enabled else {
            pendingKey = nil
            pendingFrames = 0
            dropHazards()
            return
        }

        guard let cue = cue else {
            pendingKey = nil
            pendingFrames = 0
            if clearSince == nil { clearSince = now }
            if let since = clearSince, now - since >= rearmAfterClearSeconds {
                lastSpokenKey = nil
            }
            return
        }

        clearSince = nil

        if cue.key == pendingKey {
            pendingFrames += 1
        } else {
            pendingKey = cue.key
            pendingFrames = 1
        }
        guard pendingFrames >= confirmFrames else { return }

        let sinceLast = now - lastSpokenAt
        if cue.key != lastSpokenKey {
            guard cue.isUrgent || sinceLast >= minGapSeconds else { return }
        } else {
            guard sinceLast >= (cue.repeatSeconds ?? repeatSeconds) else { return }
        }

        lastSpokenKey = cue.key
        lastSpokenAt = now
        say(cue.spokenText, priority: cue.isUrgent ? .urgentHazard : .hazard)
    }

    /// Forget hazard state (used when detections are cleared, e.g. going indoors).
    /// Navigation speech is left alone.
    func reset() {
        pendingKey = nil
        pendingFrames = 0
        lastSpokenKey = nil
        clearSince = nil
        dropHazards()
    }

    private func dropHazards() {
        queue.removeAll { $0.priority >= .hazard }
        if let cur = current, cur.priority >= .hazard, synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Queue

    private func pump() {
        guard current == nil else { return }

        let now = Date().timeIntervalSince1970
        queue.removeAll { $0.priority >= .hazard && now - $0.enqueuedAt > staleHazardSeconds }

        guard !queue.isEmpty else {
            releaseAudioSessionIfIdle()
            return
        }

        var bestIdx = 0
        for i in queue.indices where queue[i].priority > queue[bestIdx].priority {
            bestIdx = i
        }
        let item = queue.remove(at: bestIdx)
        current = item

        activateAudioSession()
        let utterance = AVSpeechUtterance(string: item.text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = item.rate
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }

    private func finishCurrent() {
        let done = current
        current = nil
        done?.completion?()
        pump()
    }

    // MARK: - Audio session

    private func activateAudioSession() {
        guard GuidanceSpeaker.configuresAudioSession, !suspendSessionChanges else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    private func releaseAudioSessionIfIdle() {
        guard GuidanceSpeaker.configuresAudioSession, !suspendSessionChanges else { return }
        guard current == nil, queue.isEmpty, !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finishCurrent() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { self.finishCurrent() }
    }

    // MARK: - Beep synthesis

    private static func makeBeepPlayer() -> AVAudioPlayer? {
        let sampleRate = 44100.0
        let duration = 0.18
        let frequency = 880.0
        let count = Int(sampleRate * duration)

        var data = Data()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }

        data.append(contentsOf: Array("RIFF".utf8))
        put32(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        put32(16)
        put16(1)                              // PCM
        put16(1)                              // mono
        put32(UInt32(sampleRate))
        put32(UInt32(sampleRate) * 2)
        put16(2)
        put16(16)
        data.append(contentsOf: Array("data".utf8))
        put32(UInt32(count * 2))

        for i in 0..<count {
            let t = Double(i) / sampleRate
            let envelope = min(1.0, min(t / 0.01, (duration - t) / 0.03))
            let sample = sin(2.0 * Double.pi * frequency * t) * max(0.0, envelope) * 0.6
            put16(UInt16(bitPattern: Int16(sample * Double(Int16.max))))
        }

        let player = try? AVAudioPlayer(data: data)
        player?.volume = 1.0
        player?.prepareToPlay()
        return player
    }
}
