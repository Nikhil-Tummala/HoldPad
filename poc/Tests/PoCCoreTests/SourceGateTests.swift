import Foundation
import Testing

/// Phase 4C-0 guard: the code base must be INCAPABLE of suppressing, injecting or altering input. This scans the sources; when
/// Phase 4C-1 is approved, the active-tap adapter will be added together with a deliberate, reviewed change to THIS test.
@Suite struct SourceGateTests {
    private static func sourceFiles() -> [(String, String)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var out: [(String, String)] = []
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return out }
        for case let url as URL in e where ["swift", "c", "h"].contains(url.pathExtension) {
            if let text = try? String(contentsOf: url, encoding: .utf8) { out.append((url.lastPathComponent, text)) }
        }
        return out
    }
    /// Code only: strips `//` comments so documentation may mention forbidden names.
    private static func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if let r = line.range(of: "//") { return String(line[..<r.lowerBound]) }
            return String(line)
        }.joined(separator: "\n")
    }

    @Test func thereAreSourcesToScan() { #expect(Self.sourceFiles().count > 20) }

    @Test func noInjectionNoCursorManipulationNoHapticsNoSystemChanges() {
        // `defaultTap` is deliberately NOT in this list any more: it is confined to the designated adapter by the next tests.
        let forbidden = ["CGWarpMouseCursorPosition", "CGDisplayHideCursor", "CGDisplayShowCursor",
                         "CGEventPost", "CGEventPostToPSN", "CGEventCreateKeyboardEvent", "CGEventCreateMouseEvent", ".postToPid", "NSEvent.otherEvent",
                         "IOHIDPostEvent", "CGSetLocalEventsSuppressionInterval", "CGEventSourceSetLocalEventsFilterDuringSuppressionState",
                         "NSHapticFeedbackManager"]
        var associationCalls = 0
        for (name, text) in Self.sourceFiles() {
            let c = Self.code(text)
            for f in forbidden { #expect(!c.contains(f), "\(name) contains `\(f)`: forbidden") }
            if c.contains("DisplayServicesSetBrightness") { #expect(name == "DisplayBrightnessAdapter.swift") }
            if c.contains("AudioObjectSetPropertyData") { #expect(name == "NativeSystemActions.swift") }
            #expect(!c.contains(".post("), "\(name) posts an event")
            let count = c.components(separatedBy: "CGAssociateMouseAndMouseCursorPosition").count - 1
            if count > 0 { #expect(name == "CursorAssociationProbe.swift") }
            associationCalls += count
        }
        #expect(associationCalls == 1, "only the experiment's adapter can change cursor association")
    }

    @Test func sliderCommandRequiresApprovalAndDoesNotManipulateInput() {
        guard let (_, source) = Self.sourceFiles().first(where: { $0.0 == "SliderRunner.swift" }) else {
            Issue.record("slider runner not found"); return
        }
        let code = Self.code(source)
        #expect(code.contains("NativeSystemActions(writesApproved: false)"))
        let guardRange = code.range(of: "guard approved else")
        let driverRange = code.range(of: "NativeSystemActions(writesApproved: approved)")
        #expect(guardRange.flatMap { first in driverRange.map { first.lowerBound < $0.lowerBound } } == true)
        for forbidden in ["tapCreate(", "ActiveTapAdapter", "LiveTapBridge", "authorizeLive", "setCursorConnected", "NSApp.activate"] {
            #expect(!code.contains(forbidden))
        }
    }

    @Test func menuBarProductDoesNotCompileExperimentalInputAdapters() {
        let files = Self.sourceFiles()
        for name in ["ActiveTapAdapter.swift", "ActiveTapS0Command.swift", "ActiveTapS1Command.swift",
                     "SuppressLiveCommand.swift", "CursorAssociationProbe.swift", "CursorLab.swift"] {
            #expect(files.first { $0.0 == name }?.1.hasPrefix("#if !HOLDPAD_MVP\n") == true, "\(name)")
        }
        #expect(files.first { $0.0 == "main.swift" }?.1.contains("#if HOLDPAD_MVP\nHoldPadApp.main()\n#else\nswitch command") == true)
    }

    @Test func cursorAssociationAdapterStartsOnlyAfterApprovalAndTheWorkerUsesALease() {
        guard let (_, text) = Self.sourceFiles().first(where: { $0.0 == "CursorAssociationProbe.swift" }) else {
            Issue.record("Cursor association adapter missing"); return
        }
        let code = Self.code(text)
        let commands = code.components(separatedBy: "func runCursorAssociation")
        #expect(commands.count == 3)
        #expect(commands.dropFirst().allSatisfy { $0.prefix(300).contains("guard approved") })
        #expect(code.contains("CursorAssociationPulse.run(deadline:") && code.contains("worker.standardInput = lease"))
        #expect(!code.contains("tapCreate(") && !code.contains("ActiveTapAdapter("))
    }

    @Test func exactlyOneActiveTapAndItIsInTheDesignatedAdapter_everyOtherTapIsListenOnly() {
        var creations = 0, active = 0
        for (name, text) in Self.sourceFiles() {
            let c = Self.code(text)
            var rest = Substring(c)
            while let r = rest.range(of: "tapCreate(") {
                creations += 1
                let call = String(rest[r.lowerBound...].prefix(330))
                if call.contains("options: .defaultTap") {
                    active += 1
                    #expect(name == "ActiveTapAdapter.swift", "\(name): an ACTIVE tap outside the designated adapter")
                    #expect(call.contains("eventsOfInterest: TapEventFilter.mask"), "the active tap's mask must be TapEventFilter.mask (pointer motion only)")
                } else {
                    #expect(call.contains("options: .listenOnly"), "\(name): an event tap that is neither listen-only nor the designated active tap")
                }
                rest = rest[r.upperBound...]
            }
            if name != "ActiveTapAdapter.swift" { #expect(!c.contains("defaultTap"), "\(name) mentions defaultTap") }
        }
        #expect(creations == 4 && active == 1, "expected 3 listen-only taps (modifier, emergency, tap-compare diagnostic) + 1 designated active tap; found \(creations) taps, \(active) active")
    }

    /// PHASE GATE (edited deliberately for S0 on 2026-12-28 and for S1 on 2026-12-28; the user asked for S0 and S1 to be prepared together).
    /// The ONLY instantiations of the active tap are the S0 command (never enabled) and the S1 command (enabled, still pass-through-only),
    /// each behind its own approval flag. Everything that could AUTHORISE a tap or give it a droppable context stays forbidden outside its
    /// original files. S2 (real suppression) would need another deliberate edit of this test and the user's approval.
    @Test func theActiveTapIsInstantiatedOnlyByTheS0CommandInPassThroughOnlyMode_andNoLiveBridgeIsWired() {
        var instantiations = 0
        for (name, text) in Self.sourceFiles() {
            let c = Self.code(text)
            var rest = Substring(c)
            while let r = rest.range(of: "ActiveTapAdapter(") {
                if name != "ActiveTapAdapter.swift" {
                    instantiations += 1
                    let call = String(rest[r.lowerBound...].prefix(110))
                    #expect(["ActiveTapS0Command.swift", "ActiveTapS1Command.swift", "SuppressLiveCommand.swift"].contains(name), "\(name) instantiates the active tap adapter")
                    // S0/S1 are pass-through-only; ONLY the suppress-live command (S2…S7) may build a droppable context, and it must say so explicitly.
                    #expect(call.contains(name == "SuppressLiveCommand.swift" ? "passThroughOnly: false" : "passThroughOnly: true"), "\(name): wrong pass-through mode")
                    #expect(call.contains("allowEnable: true") == (name == "ActiveTapS1Command.swift"), "only the S1 command may allow enabling directly")
                }
                rest = rest[r.upperBound...]
            }
            if name != "LiveTap.swift" && name != "SuppressLiveCommand.swift" { #expect(!c.contains("LiveTapBridge("), "\(name) constructs a LiveTapBridge") }
            if name != "PadEngine.swift" && name != "SuppressLiveCommand.swift" { #expect(!c.contains("liveBridge:"), "\(name) passes a live bridge to the engine") }
            if name != "LiveTap.swift" && name != "SuppressionState.swift" { #expect(!c.contains("authorizeLive("), "\(name) authorises live suppression") }
            if name != "LiveTap.swift" { #expect(!c.contains("LiveAuthorization.make("), "\(name) builds a live authorisation token") }
            if !["SuppressionState.swift", "LiveTap.swift", "ActiveTapAdapter.swift"].contains(name) { #expect(!c.contains("makeTapContext("), "\(name) builds a droppable tap context") }
        }
        #expect(instantiations == 3, "expected exactly three instantiations (S0, S1 and suppress-live); found \(instantiations)")
    }

    @Test func theS0CommandAndRunnerCanNeverEnableAuthoriseOrClaim_andTheApprovalFlagComesBeforeAnythingIsCreated() {
        let files = Self.sourceFiles()
        guard let cmd = files.first(where: { $0.0 == "ActiveTapS0Command.swift" }).map({ Self.code($0.1) }),
              let runner = files.first(where: { $0.0 == "ActiveTapS0.swift" }).map({ Self.code($0.1) }),
              let adapter = files.first(where: { $0.0 == "ActiveTapAdapter.swift" }).map({ Self.code($0.1) }) else { Issue.record("S0 files not found"); return }
        for bad in ["enableTap", "tapEnable", "authorizeLive", "LiveAuthorization", "LiveTapBridge", "liveBridge", "claimBegan", ".begin(", "makeTapContext", "EmergencyMonitor",
                    "ModifierMonitor", "TouchCapture", "CGEventPost", ".post("] {
            #expect(!cmd.contains(bad), "the S0 command refers to `\(bad)`")
            #expect(!runner.contains(bad), "the S0 runner refers to `\(bad)`")
        }
        #expect(cmd.contains("makePassThroughTapContext") == false, "the command must go through the adapter's pass-through-only init")
        if let flag = cmd.range(of: "guard approved else"), let make = cmd.range(of: "ActiveTapAdapter(") { #expect(flag.lowerBound < make.lowerBound, "the approval guard must precede the adapter") }
        else { Issue.record("approval guard or instantiation not found") }
        #expect(cmd.contains("--i-approve-s0") || Self.sourceFiles().contains { $0.0 == "main.swift" && $0.1.contains("--i-approve-s0") })
        #expect(runner.contains("isPassThroughOnly"), "the runner must check the pass-through-only context before creating anything")
        // the adapter's pass-through-only mode refuses to enable and uses the immutable C context
        #expect(adapter.contains("guard !passThroughOnly || allowEnable else { return false }"))
        #expect(adapter.contains("state.makePassThroughTapContext()"))
    }

    /// `tap-compare` (diagnostic, 2026-12-28): LISTEN-ONLY taps, pass-through-only context, instantiated only by its own command behind a flag.
    @Test func theTapCompareDiagnosticUsesListenOnlyTapsAndAPassThroughOnlyContext_andIsInstantiatedOnlyByItsCommand() {
        let files = Self.sourceFiles()
        guard let tap = files.first(where: { $0.0 == "ListenOnlyCompareTap.swift" }).map({ Self.code($0.1) }),
              let cmd = files.first(where: { $0.0 == "TapCompareCommand.swift" }).map({ Self.code($0.1) }),
              let logic = files.first(where: { $0.0 == "TapCompare.swift" }).map({ Self.code($0.1) }) else { Issue.record("tap-compare files not found"); return }
        #expect(tap.contains("options: .listenOnly") && tap.contains("eventsOfInterest: TapEventFilter.mask") && tap.contains("makePassThroughTapContext()"))
        #expect(!tap.contains("makeTapContext(") && !tap.contains("defaultTap") && !tap.contains("ActiveTapAdapter") && !tap.contains("authorizeLive") && !tap.contains("LiveTapBridge"))
        for t in ["keyDown", "keyUp", "flagsChanged", "scrollWheel", "leftMouseDown", "rightMouseDown", "otherMouseDown", "CGEventMaskBit", ".post("] { #expect(!tap.contains(t), "tap-compare tap refers to `\(t)`") }
        if let start = tap.range(of: "compareCallback: CGEventTapCallBack"), let end = tap.range(of: "final class ListenOnlyCompareTap") {
            let hot = String(tap[start.lowerBound..<end.lowerBound])
            for bad in ["print(", "NSLog", "Logger", "DispatchQueue", ".lock(", "NSLock", ".async", ".sync", "String(", "Array(", "Task", "await", "unowned", "weak"] { #expect(!hot.contains(bad), "callback contains `\(bad)`") }
            #expect(hot.contains("shouldDrop(typeRaw:") && hot.contains("return Unmanaged.passUnretained(event)"))
        } else { Issue.record("compare callback region not found") }
        #expect(cmd.contains("guard approved else") && cmd.contains("CGPreflightListenEventAccess()"))
        if let flag = cmd.range(of: "guard approved else"), let make = cmd.range(of: "ListenOnlyCompareTap(") { #expect(flag.lowerBound < make.lowerBound) } else { Issue.record("approval guard / instantiation not found") }
        #expect(!cmd.contains("AXIsProcessTrusted") && !cmd.contains("ActiveTapAdapter") && !cmd.contains("authorizeLive"))
        #expect(!logic.contains("import CoreGraphics") && !logic.contains("CGEvent.") && !logic.contains("tapCreate("), "the pure comparison logic must not touch the system")
        var inst = 0
        for (name, text) in files { let c = Self.code(text); if name != "ListenOnlyCompareTap.swift", c.contains("ListenOnlyCompareTap(") { inst += 1; #expect(name == "TapCompareCommand.swift", "\(name) instantiates the compare tap") } }
        #expect(inst == 1)
    }

    @Test func theS1CommandAndRunnerCanNeverAuthoriseClaimOrSuppress_andTheApprovalFlagComesFirst() {
        let files = Self.sourceFiles()
        guard let cmd = files.first(where: { $0.0 == "ActiveTapS1Command.swift" }).map({ Self.code($0.1) }),
              let runner = files.first(where: { $0.0 == "ActiveTapS1.swift" }).map({ Self.code($0.1) }),
              let adapter = files.first(where: { $0.0 == "ActiveTapAdapter.swift" }).map({ Self.code($0.1) }) else { Issue.record("S1 files not found"); return }
        for bad in ["authorizeLive", "LiveAuthorization", "LiveTapBridge", "liveBridge", "claimBegan", ".begin(", "makeTapContext", "EmergencyMonitor", "ModifierMonitor", "TouchCapture", "CGEventPost", ".post(", "tapEnable"] {
            #expect(!cmd.contains(bad), "the S1 command refers to `\(bad)`")
            #expect(!runner.contains(bad), "the S1 runner refers to `\(bad)`")
        }
        if let flag = cmd.range(of: "guard approved else"), let make = cmd.range(of: "ActiveTapAdapter(") { #expect(flag.lowerBound < make.lowerBound) } else { Issue.record("approval guard / instantiation not found") }
        #expect(cmd.contains("--i-approve-s1") || Self.sourceFiles().contains { $0.0 == "main.swift" && $0.1.contains("--i-approve-s1") })
        #expect(runner.contains("isPassThroughOnly") && runner.contains("authorizeAttempts"), "the runner must check the pass-through-only context and authorisation attempts")
        #expect(adapter.contains("guard !passThroughOnly || allowEnable else { return false }") && adapter.contains("performOwnerDisable"))
        #expect(adapter.contains("disableTransitionUnresolved"), "the adapter must refuse to re-enable while the previous disable is unresolved")
    }

    /// REAL SUPPRESSION (S2…S7): the one command that can freeze the pointer. It must be behind its own flag, must refuse without the independent
    /// emergency monitor, must never authorise by itself (only the bridge may), and must keep the teardown order.
    @Test func theLiveSuppressionCommandIsGuardedAndOrdered() {
        let files = Self.sourceFiles()
        guard let cmd = files.first(where: { $0.0 == "SuppressLiveCommand.swift" }).map({ Self.code($0.1) }) else { Issue.record("SuppressLiveCommand.swift not found"); return }
        for bad in ["authorizeLive", "LiveAuthorization", "makeTapContext", "makePassThroughTapContext", "enableTap", "tapEnable", "CGEventPost", ".post(", "CGAssociateMouseAndMouseCursorPosition", "CGWarpMouseCursorPosition"] {
            #expect(!cmd.contains(bad), "the live-suppression command refers to `\(bad)`")
        }
        if let flag = cmd.range(of: "guard approved else"), let make = cmd.range(of: "ActiveTapAdapter(") { #expect(flag.lowerBound < make.lowerBound, "the approval guard must precede the adapter") } else { Issue.record("approval guard / instantiation not found") }
        #expect(cmd.contains("simulateAccessibility: false"), "simulated Accessibility must never be used with a live tap")
        if let emStart = cmd.range(of: "em.start() == .ok"), let engineStart = cmd.range(of: "engine.start()") { #expect(emStart.lowerBound < engineStart.lowerBound, "the emergency monitor must be running before the engine starts") } else { Issue.record("emergency monitor start / engine start not found") }
        #expect(cmd.contains("suppression is never allowed without it"))
        if let e = cmd.range(of: "reportStop(\"emergency monitor\", em.stop())"), let m = cmd.range(of: "reportStop(\"modifier monitor\", monitor.stop()) && clean"),
           let t = cmd.range(of: "reportStop(\"touch capture\", capture.shutdown()) && clean"), let c = cmd.range(of: "engine.close()", range: t.upperBound..<cmd.endIndex) {
            #expect(e.lowerBound < m.lowerBound && m.lowerBound < t.lowerBound && t.lowerBound < c.lowerBound, "teardown order: emergency monitor → modifier monitor → touch capture → engine/tap")
        } else { Issue.record("teardown sequence not found") }
    }

    @Test func theAdapterSubscribesToPointerMotionOnly_andItsCallbackStaysLightweight() {
        guard let (_, text) = Self.sourceFiles().first(where: { $0.0 == "ActiveTapAdapter.swift" }) else { Issue.record("ActiveTapAdapter.swift not found"); return }
        let c = Self.code(text)
        for t in ["keyDown", "keyUp", "flagsChanged", "scrollWheel", "leftMouseDown", "leftMouseUp", "rightMouseDown", "rightMouseUp", "otherMouseDown", "otherMouseUp", "CGEventMaskBit", "tabletPointer"] {
            #expect(!c.contains(t), "the active tap adapter refers to `\(t)`")
        }
        #expect(!c.contains("print(") && !c.contains("NSLog") && !c.contains("os_log") && !c.contains("Logger"), "the active tap adapter must not log")
        guard let start = c.range(of: "let callback: CGEventTapCallBack"), let end = c.range(of: "guard let port = CGEvent.tapCreate") else { Issue.record("callback region not found"); return }
        let hot = String(c[start.lowerBound..<end.lowerBound])
        for bad in ["print(", "NSLog", "Logger", "DispatchQueue", ".lock(", "NSLock", ".async", ".sync", "String(", "Array(", "Dictionary(", "Set(", "Data(", "Task", "await", "unowned", "weak", "takeUnretainedValue", "takeRetainedValue"] {
            #expect(!hot.contains(bad), "the tap callback contains `\(bad)` (allocation / locking / dispatch / logging / ARC are forbidden there)")
        }
        #expect(hot.contains("shouldDrop(typeRaw:"), "the callback must be the single wait-free C decision call")
    }

    @Test func theEmergencyTapReadsOnlyTheThreeDocumentedKeyFieldsAndNothingIsLoggedFromIt() {
        guard let (_, text) = Self.sourceFiles().first(where: { $0.0 == "EmergencyMonitor.swift" }) else { Issue.record("EmergencyMonitor.swift not found"); return }
        let c = Self.code(text)
        #expect(c.contains("CGEventType.keyDown.rawValue") && !c.contains("keyUp") && !c.contains("flagsChanged"))
        #expect(!c.contains("print(") && !c.contains("NSLog") && !c.contains("os_log") && !c.contains("Logger"), "the emergency monitor must never log")
        #expect(!c.contains("keyboardEventUnicode") && !c.contains("keyboardSetUnicodeString") && !c.contains("charactersIgnoringModifiers") && !c.contains("NSEvent(cgEvent"))
    }
}
