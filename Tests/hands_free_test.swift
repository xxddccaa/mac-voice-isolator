import Foundation

@main
struct HandsFreeTests {
    static func main() {
        let silence = [Float](repeating: 0, count: 1280)
        let voice = [Float](repeating: 0.02, count: 1280)
        var detector = VerifiedSpeech()
        precondition(!detector.detected(silence))
        precondition(!detector.detected([1] + silence.dropFirst()))
        precondition(detector.detected(voice))
        precondition(!detector.detected(silence))
        let firstHalf = Array(silence.prefix(800) + voice.prefix(480))
        let secondHalf = Array(voice.prefix(480) + silence.prefix(800))
        precondition(!detector.detected(firstHalf))
        guard detector.detected(secondHalf) else {
            print("Missed 60 ms of verified speech split between two blocks")
            exit(1)
        }
        detector = VerifiedSpeech()
        precondition(!detector.detected(Array(voice.prefix(639))))
        precondition(detector.detected([0.02]))
        precondition(!detector.detected(silence))
        precondition(!detector.detected(Array(voice.prefix(480))))
        precondition(!detector.detected(silence))
        precondition(!detector.detected(Array(voice.prefix(160))))
        var standby = VoiceStandby()
        let quiet = [Float](repeating: 0.0001, count: 3840)
        for _ in 0..<19 { precondition(standby.step(quiet) == .process) }
        precondition(standby.step(quiet) == .suspend)
        precondition(standby.step(quiet) == .sleep)
        var softStart = quiet
        softStart[3839] = 0.02
        precondition(standby.step(softStart) == .wake(quiet))
        precondition(standby.step(quiet) == .process)
        for _ in 0..<60 {
            precondition(standby.step(softStart) == .process)
        }
        var session = HandsFreeDictation()
        func tick(_ now: Double, _ listener: HandsFreeDictation.Listener = .none,
                  speech: Bool = false, output: Float = 0, focused: Bool = true,
                  silence: Double = 1.2, manual: Bool = false) -> HandsFreeDictation.Action {
            session.update(now: now, listener: listener, speech: speech, output: output,
                           focused: focused, silence: silence, manualKeyDown: manual)
        }
        precondition(tick(1) == .none)
        precondition(tick(2, .other, speech: true) == .none)
        precondition(tick(3, speech: true) == .press)
        precondition(tick(3.3, speech: true) == .none)
        precondition(tick(3.6, .weType) == .open)
        precondition(tick(4.5, .weType, output: 0.03) == .none)
        precondition(tick(5.6, .weType) == .none)
        precondition(tick(5.7, .weType, speech: true) == .none)
        precondition(tick(6.2, .weType, output: 0.01) == .none)
        precondition(tick(7.5, .weType) == .finish)
        precondition(tick(7.6, .weType, speech: true) == .none)
        precondition(tick(8) == .none)
        precondition(tick(9, speech: true) == .press)
        precondition(tick(9.1, focused: false) == .finish)
        precondition(tick(9.3, speech: true) == .none)
        precondition(tick(10) == .none)
        precondition(tick(11, speech: true) == .press)
        precondition(tick(13) == .timeout)
        session = HandsFreeDictation()
        precondition(tick(14, .weType, manual: true) == .open)
        precondition(tick(25, .weType, speech: true) == .none)
        precondition(tick(26) == .finish)
        precondition(tick(26.1, .weType, manual: true) == .open)
        precondition(tick(26.2) == .finish)
        session = HandsFreeDictation()
        precondition(tick(27, speech: true) == .press)
        precondition(tick(28, .weType) == .open)
        precondition(tick(29, .other, speech: true) == .finish)
        session = HandsFreeDictation()
        precondition(tick(30, speech: true) == .press)
        precondition(tick(30.4, .weType) == .open)
        precondition(tick(95, .weType, speech: true) == .finish)
        session = HandsFreeDictation()
        precondition(tick(97, speech: true) == .press)
        precondition(tick(97.5, .weType) == .open)
        precondition(tick(99, .weType) == .finish)
        precondition(session.shouldTrimPreRoll(speech: false))
        precondition(!session.shouldTrimPreRoll(speech: true))
        precondition(tick(99.1, .weType, speech: true) == .none)
        guard tick(99.2, speech: true) == .press else {
            print("The next utterance was suppressed after the previous dictation closed")
            exit(1)
        }
        session.cancel(now: 99.3)
        precondition(session.shouldTrimPreRoll(speech: true))
        precondition(!session.isAutomatic && !session.isSending)
        precondition(tick(99.4, .weType, speech: true) == .none)
        precondition(tick(99.6, speech: true) == .none)
        session = HandsFreeDictation()
        precondition(tick(100, speech: true) == .press)
        precondition(tick(100.2, .weType) == .open)
        precondition(tick(101, .weType, silence: 2) == .none)
        precondition(tick(102.3, .weType, silence: 2) == .finish)
        precondition(tick(102.6, .weType) == .none)
        guard tick(104, .weType) == .timeout else {
            print("WeType kept reading indefinitely after the shortcut was released")
            exit(1)
        }
        session = HandsFreeDictation()
        precondition(tick(105, speech: true) == .press)
        precondition(tick(105.2, .weType) == .open)
        precondition(tick(105.6, .weType, focused: false) == .finish)
        precondition(!session.isAutomatic && !session.isSending)
        precondition(tick(105.7, .weType, speech: true) == .none)
        precondition(tick(106, speech: true) == .none)
        precondition(tick(106.5) == .none)
        precondition(tick(107, speech: true) == .press)
        precondition(tick(107.2, .weType) == .open)
        precondition(tick(108.1, .weType, silence: 0.8) == .finish)
        session = HandsFreeDictation()
        precondition(tick(110, speech: true) == .press)
        precondition(tick(110.1, focused: false) == .finish)
        precondition(tick(110.5) == .none)
        guard tick(110.6, .weType) == .none else {
            print("A cancelled request reopened as manual dictation without a key press")
            exit(1)
        }
        precondition(tick(110.7, .weType, focused: false, manual: true) == .none)
        var handoff = WeTypeHandoff.pending
        handoff.observe(weTypeReading: false, manualKeyDown: false)
        precondition(handoff == .pending)
        handoff.observe(weTypeReading: true, manualKeyDown: false)
        precondition(handoff == .connected)
        handoff.observe(weTypeReading: true, manualKeyDown: true)
        precondition(handoff == .connected)
        handoff.observe(weTypeReading: false, manualKeyDown: false)
        precondition(handoff == .clear)
        handoff = .pending
        handoff.observe(weTypeReading: true, manualKeyDown: true)
        precondition(handoff == .clear)
        print("Hands-free: onset, short pauses, delayed tail, focus, manual mode, timeout and limits passed")
    }
}
