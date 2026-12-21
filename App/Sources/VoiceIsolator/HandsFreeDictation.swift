import Foundation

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
    private enum Phase { case idle, connecting, speaking, manual, closing, cooldown }

    private var phase = Phase.idle
    private var pressedAt: TimeInterval = 0
    private var releasedAt: TimeInterval = 0
    private var lastSpeech: TimeInterval = 0
    var isWaiting: Bool { phase == .idle || phase == .cooldown || phase == .closing }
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

    mutating func update(now: TimeInterval, listener: Listener, speech: Bool, output: Float,
                         focused: Bool, silence: TimeInterval, manualKeyDown: Bool = false) -> Action {
        if phase == .closing && listener == .none { phase = .idle }
        if (phase == .closing || phase == .cooldown) && listener == .weType && now - releasedAt >= 1.5 {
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
            if now - pressedAt >= 1.5 {
                cancel(now: now)
                return .timeout
            }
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
        }
        return .none
    }
}
