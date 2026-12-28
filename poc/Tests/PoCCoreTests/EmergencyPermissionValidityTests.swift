import Foundation
import Testing
@testable import PoCCore

private let ms: UInt64 = 1_000_000
private let ctrl: UInt64 = 0x40000, opt: UInt64 = 0x80000, cmd: UInt64 = 0x100000

@Suite struct EmergencyDetectorTests {
    @Test func threeEscapesWithinTheWindowTrigger() {
        var d = EmergencyDetector()
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 0) == nil)
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 300 * ms) == nil)
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 600 * ms) == .escapeTriple)
    }

    @Test func autoRepeatIsIgnoredEntirely() {
        var d = EmergencyDetector()
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 0) == nil)
        for i in 1...200 { #expect(d.keyDown(.escape, isRepeat: true, flags: 0, atNs: UInt64(i) * 30 * ms) == nil) }   // holding Esc for 6 s
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 6_100 * ms) == nil)                                // 2nd real press, window long gone → count restarts
    }

    @Test func aRepeatDoesNotResetAnotherKeysInterruption_butARealOtherKeyDoes() {
        var d = EmergencyDetector()
        _ = d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 0)
        _ = d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 100 * ms)
        _ = d.keyDown(.other, isRepeat: true, flags: 0, atNs: 150 * ms)                       // a repeat of some key: ignored
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 200 * ms) == .escapeTriple)
        var e = EmergencyDetector()
        _ = e.keyDown(.escape, isRepeat: false, flags: 0, atNs: 0)
        _ = e.keyDown(.escape, isRepeat: false, flags: 0, atNs: 100 * ms)
        _ = e.keyDown(.other, isRepeat: false, flags: 0, atNs: 150 * ms)                      // a real other key between: sequence broken
        #expect(e.keyDown(.escape, isRepeat: false, flags: 0, atNs: 200 * ms) == nil)
    }

    @Test func slowPressesDoNotTrigger_andTheWindowIsMeasuredFromTheFirst() {
        var d = EmergencyDetector()
        _ = d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 0)
        _ = d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 800 * ms)
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 1_600 * ms) == nil)       // 1.6 s after the first: too slow
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 1_700 * ms) == nil)       // the sequence restarted at 1.6 s (count 1→2)
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 1_800 * ms) == .escapeTriple)
    }

    @Test func theCounterResetsAfterATrigger() {
        var d = EmergencyDetector()
        for i in 0..<3 { _ = d.keyDown(.escape, isRepeat: false, flags: 0, atNs: UInt64(i) * 100 * ms) }
        #expect(d.keyDown(.escape, isRepeat: false, flags: 0, atNs: 400 * ms) == nil)
    }

    @Test func theModifierChordTriggersWithEitherCommandAndNeedsAllThree() {
        var d = EmergencyDetector()
        #expect(d.keyDown(.escape, isRepeat: false, flags: ctrl | opt | cmd, atNs: 0) == .modifierChord)   // either ⌘ sets the same generic mask
        #expect(d.keyDown(.escape, isRepeat: false, flags: ctrl | cmd | 0x08 | 0x100, atNs: 2_000 * ms) == nil)   // ⌃⌘ only
        #expect(d.keyDown(.escape, isRepeat: false, flags: opt | cmd, atNs: 4_000 * ms) == nil)
        #expect(d.keyDown(.other, isRepeat: false, flags: ctrl | opt | cmd, atNs: 6_000 * ms) == nil)       // ⌃⌥⌘ + another key: nothing
        #expect(d.keyDown(.escape, isRepeat: true, flags: ctrl | opt | cmd, atNs: 8_000 * ms) == nil)       // a repeat never fires it
    }

    /// The keystroke pattern from the user's real hardware log (2026-12-25, step E3 as originally worded): hold Esc ~3 s (many auto-repeats),
    /// Esc, Esc, `a`, Esc, then "Esc twice" — i.e. THREE Escapes in a row after the letter. The detector was right to fire, exactly once.
    @Test func theUsersRealE3PatternTriggersExactlyOnce_atTheThirdEscapeAfterTheLetter() {
        var d = EmergencyDetector(); var triggers: [(Int, EmergencyTrigger)] = []; var t: UInt64 = 0; var i = 0
        func esc(repeat rep: Bool = false) { t += 30 * ms; i += 1; if let r = d.keyDown(.escape, isRepeat: rep, flags: 0, atNs: t) { triggers.append((i, r)) } }
        func other() { t += 150 * ms; i += 1; if let r = d.keyDown(.other, isRepeat: false, flags: 0, atNs: t) { triggers.append((i, r)) } }
        esc()                                                    // hold: first real press…
        for _ in 0..<22 { esc(repeat: true) }                    // …then ~3 s of auto-repeat (ignored)
        t += 900 * ms; esc(); t += 200 * ms; esc()               // (2) Esc, Esc  (more than 1.5 s after the hold began, so the count restarts)
        other()                                                  // the letter a
        t += 200 * ms; esc(); t += 200 * ms; esc(); t += 200 * ms; esc()   // Esc + "Esc twice"
        #expect(triggers.count == 1 && triggers[0].1 == .escapeTriple)
        #expect(triggers[0].0 == i, "it must fire on the very last Escape, not earlier")
    }

    @Test func theRewordedE3SequenceNeverTriggers() {
        var d = EmergencyDetector(); var t: UInt64 = 0; var fired = 0
        func key(_ k: EmergencyKey, rep: Bool = false, gap: UInt64 = 200) { t += gap * ms; if d.keyDown(k, isRepeat: rep, flags: 0, atNs: t) != nil { fired += 1 } }
        key(.escape); for _ in 0..<95 { key(.escape, rep: true, gap: 30) }      // (1) hold 3 s
        key(.other)                                                             // a
        key(.escape); key(.escape); key(.other)                                 // Esc, Esc, b
        key(.escape, gap: 400); key(.escape, gap: 2_000); key(.escape, gap: 2_000)   // (4) slow: Esc … Esc … Esc
        key(.other)                                                             // c
        #expect(fired == 0)
    }

    @Test func nonEscapeTrafficNeverTriggersAnything() {
        var d = EmergencyDetector()
        for i in 0..<1000 { #expect(d.keyDown(.other, isRepeat: i % 3 == 0, flags: UInt64(i) & 0xFFFFF, atNs: UInt64(i) * ms) == nil) }
    }

    @Test func escapeCombinedWithOrdinaryShortcutsStillCountsAsEscape() {
        var d = EmergencyDetector()                                                          // ⌘+Esc ×3 (no ⌃⌥) is still three Escapes
        _ = d.keyDown(.escape, isRepeat: false, flags: cmd, atNs: 0)
        _ = d.keyDown(.escape, isRepeat: false, flags: cmd, atNs: 100 * ms)
        #expect(d.keyDown(.escape, isRepeat: false, flags: cmd, atNs: 200 * ms) == .escapeTriple)
    }
}

@Suite struct PermissionStateTests {
    @Test func startsUnknownAndSuppressionIsNotAllowed() {
        let p = PermissionState()
        #expect(p.inputMonitoring == .unknown && p.accessibility == .unknown && !p.suppressionAllowed)
    }

    @Test func accessibilityIsOnlyGrantedByASuccessfulActiveTapNotByAPreflight() {
        var p = PermissionState()
        p.preflight(inputMonitoring: true, accessibilityTrusted: true)
        #expect(p.inputMonitoringOK && p.accessibility == .unknown && !p.suppressionAllowed)     // "trusted" alone proves nothing
        p.activeTapCreated(success: true)
        #expect(p.suppressionAllowed)
        p.activeTapCreated(success: false)
        #expect(p.accessibility == .revoked && !p.suppressionAllowed)
    }

    @Test func aTapThatCannotBeCreatedMeansDeniedNotGranted() {
        var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: false)
        #expect(p.accessibility == .denied)
        p.activeTapCreated(success: false)
        #expect(p.accessibility == .denied && !p.suppressionAllowed)
    }

    @Test func revocationIsDetectedByPreflightOrByTheTapBeingDisabled() {
        var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: true); p.activeTapCreated(success: true)
        let lost = p.preflight(inputMonitoring: true, accessibilityTrusted: false)
        #expect(lost)                                                                             // reports "lost"
        #expect(p.accessibility == .revoked && !p.suppressionAllowed)
        var q = PermissionState(); q.preflight(inputMonitoring: true, accessibilityTrusted: true); q.activeTapCreated(success: true)
        let first = q.activeTapDisabledByUser()
        #expect(first && q.accessibility == .revoked && !q.suppressionAllowed)
        let second = q.activeTapDisabledByUser()
        #expect(!second)                                                                          // second time: nothing new
        q.activeTapCreated(success: true)                                                        // user re-granted and the tap was recreated
        #expect(q.suppressionAllowed)
    }

    @Test func inputMonitoringLossIsReportedOnceAndRecoversOnReGrant() {
        var p = PermissionState()
        let a = p.preflight(inputMonitoring: true, accessibilityTrusted: true)
        let b = p.preflight(inputMonitoring: false, accessibilityTrusted: true)                   // granted → lost
        let c = p.preflight(inputMonitoring: false, accessibilityTrusted: true)
        #expect(!a && b && !c && p.inputMonitoring == .revoked)
        p.preflight(inputMonitoring: true, accessibilityTrusted: true)
        #expect(p.inputMonitoring == .granted)
    }

    @Test func neverGrantedMeansDeniedNotRevoked() {
        var p = PermissionState()
        let lost = p.preflight(inputMonitoring: false, accessibilityTrusted: false)
        #expect(!lost && p.inputMonitoring == .denied && p.accessibility == .denied)
    }
}

@Suite struct FrameValidityTests {
    private func clean() -> Result<DecodedFrame, DecodeFailure> {
        .success(DecodedFrame(contacts: [Contact(identifier: 1, stateRaw: 4, x: 0.5, y: 0.5, frame: 1, timestamp: 1)], stride: 96, strideEstablished: true, issues: []))
    }

    @Test func onlyACleanDecodeWithNoAnomaliesIsValid() {
        #expect(FrameValidity.evaluate(decode: clean(), trackerAnomalies: 0).isValid)
    }

    @Test func decodeFailuresAreInvalid() {
        for f: DecodeFailure in [.unbounded, .oversize(99), .insufficientBytes(needed: 136, have: 100), .headerMismatch("x")] {
            #expect(!FrameValidity.evaluate(decode: .failure(f), trackerAnomalies: 0).isValid)
        }
    }

    @Test func implausibleContactsAreInvalid() {
        let bad: [DecodeIssue] = [.nonFiniteCoordinate(id: 1), .coordinateOutOfRange(id: 1, x: 2, y: 0), .unknownState(id: 1, raw: 9)]
        for issue in bad {
            let r: Result<DecodedFrame, DecodeFailure> = .success(DecodedFrame(contacts: [], stride: 96, strideEstablished: true, issues: [issue]))
            #expect(!FrameValidity.evaluate(decode: r, trackerAnomalies: 0).isValid, "\(issue)")
        }
    }

    @Test func trackerAnomaliesMakeAFrameInvalid() {
        #expect(!FrameValidity.evaluate(decode: clean(), trackerAnomalies: 1).isValid)
    }
}
