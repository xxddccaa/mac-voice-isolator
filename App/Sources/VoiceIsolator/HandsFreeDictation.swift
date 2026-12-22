import Foundation

struct HandsFreeSession {
    enum Interruption: String { case lock, displaySleep, systemSleep, inactiveSession }

    var enabled = false
    private var interruptions = Set<Interruption>()
    var isSuspended: Bool { !interruptions.isEmpty }
    var canListen: Bool { enabled && !isSuspended }

    mutating func setInterrupted(_ reason: Interruption, active: Bool) -> Bool {
        let wasListening = canListen
        if active { interruptions.insert(reason) } else { interruptions.remove(reason) }
        return wasListening != canListen
    }
}

enum WeTypeHandoff {
    case clear, pending, connected

    mutating func observe(weTypeReading: Bool, manualKeyDown: Bool) {
        switch self {
        case .pending where weTypeReading:
            self = manualKeyDown ? .clear : .connected
        case .connected where !weTypeReading:
            self = .clear
        default:
            break
        }
    }
}

struct HandsFreeDictation {
    enum Listener { case none, weType, other }
    enum Action { case none, press, open, finish, timeout }
    private enum Phase { case idle, connecting, speaking, manual, closing, cooldown, recovering }

    private var phase = Phase.idle
    private var pressedAt: TimeInterval = 0
    private var releasedAt: TimeInterval = 0
    private var lastSpeech: TimeInterval = 0
    var isWaiting: Bool { phase == .idle || phase == .cooldown || phase == .closing || isRecovering }
    var isRecovering: Bool { phase == .recovering }
    var isAutomatic: Bool { phase == .connecting || phase == .speaking }
    var isSending: Bool { phase == .speaking || phase == .manual }

    func shouldTrimPreRoll(speech: Bool) -> Bool {
        isWaiting && !(phase == .closing && speech)
    }

    mutating func cancel(now: TimeInterval) {
        phase = .cooldown
        releasedAt = now
        lastSpeech = now
    }

    mutating func recover(now: TimeInterval) {
        phase = .recovering
        lastSpeech = now
    }

    mutating func update(now: TimeInterval, listener: Listener, speech: Bool, output: Float,
                         focused: Bool, silence: TimeInterval, manualKeyDown: Bool = false) -> Action {
        if phase == .closing && listener == .none { phase = .idle }
        if (phase == .connecting && now - pressedAt >= 1.5) ||
            ((phase == .closing || phase == .cooldown) && listener == .weType && now - releasedAt >= 1.5) {
            recover(now: now)
            return .timeout
        }
        if speech || output >= 0.005 { lastSpeech = now }
        if isAutomatic && (!focused || listener == .other || now - pressedAt >= 55) {
            cancel(now: now)
            return .finish
        }
        switch phase {
        case .idle:
            if listener == .weType && manualKeyDown && focused {
                phase = .manual
                return .open
            }
            if listener == .none, speech, focused {
                phase = .connecting
                pressedAt = now
                return .press
            }
        case .connecting:
            if listener == .weType {
                phase = .speaking
                lastSpeech = now
                return .open
            }
        case .manual:
            if listener != .weType || !focused {
                phase = .idle
                return .finish
            }
        case .speaking:
            if listener != .weType {
                cancel(now: now)
                return .finish
            }
            if now - lastSpeech >= silence {
                phase = .closing
                releasedAt = now
                return .finish
            }
        case .closing:
            break
        case .cooldown:
            if listener == .none && now - lastSpeech >= 0.35 { phase = .idle }
        case .recovering:
            if listener != .none { lastSpeech = now }
            if now - lastSpeech >= 0.35 { phase = .idle }
        }
        return .none
    }
}
