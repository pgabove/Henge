import Foundation

/// Full macOS Focus: when a Mac may start by itself, and what the Mac is told for ⌥Tab and ⌥Space.
@main
struct MacFocusTests {
    static var failures = 0
    static func expect(_ ok: Bool, _ what: String) {
        if ok { return }
        print("FAIL: \(what)")
        failures += 1
    }

    static func main() {
        settings()
        verdicts()
        steps()
        optionTab()
        if failures > 0 { exit(1) }
        print("Full macOS Focus: all checks passed")
    }

    static func settings() {
        let name = "idream-focus-\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: name) else { return expect(false, "a place for settings") }
        defer { d.removePersistentDomain(forName: name) }
        expect(!MacFocus.isOn(d) && !MacFocus.autoStarts(d) && !MacFocus.sendsOptionTab(d), "everything is off until the mode is turned on")
        d.set(true, forKey: MacFocus.autoStartKey)
        expect(!MacFocus.autoStarts(d), "its parts do nothing without it")
        d.removeObject(forKey: MacFocus.autoStartKey)
        d.set(true, forKey: MacFocus.key)
        expect(MacFocus.autoStarts(d) && MacFocus.sendsOptionTab(d), "turning it on turns its parts on")
        d.set(false, forKey: MacFocus.autoStartKey)
        expect(!MacFocus.autoStarts(d) && MacFocus.sendsOptionTab(d), "a part can be turned off by itself")
        expect(!MacFocus.startUnfinished(d), "no start yet")
        MacFocus.noteStart(d)
        expect(MacFocus.startUnfinished(d), "a start is unfinished until macOS is up")
        MacFocus.noteUp(d)
        expect(!MacFocus.startUnfinished(d), "macOS is up")
    }

    static func verdicts() {
        func verdict(wanted: Bool = true, sessionOpen: Bool = false, macReady: Bool = true, busy: Bool = false, lastUnfinished: Bool = false) -> AutoStartPolicy.Verdict {
            AutoStartPolicy.verdict(wanted: wanted, sessionOpen: sessionOpen, macReady: macReady, busy: busy, lastUnfinished: lastUnfinished)
        }
        expect(verdict() == .go, "a Mac that is ready starts")
        expect(verdict(wanted: false) == .no, "not when it isn't wanted")
        expect(verdict(sessionOpen: true) == .no, "not over a Mac that runs")
        expect(verdict(macReady: false) == .no, "not without a Mac")
        expect(verdict(busy: true) == .no, "not while an install or a copy runs")
        expect(verdict(lastUnfinished: true) == .held, "not again after a start that never reached macOS")
        expect(verdict(wanted: false, lastUnfinished: true) == .no, "and that is only said when starts are wanted")
    }

    static func steps() {
        func step(_ elapsed: TimeInterval, quiet: TimeInterval = 0, ready: Bool = false, active: Bool = true, asking: Bool = false) -> AutoStartPolicy.Step {
            AutoStartPolicy.step(elapsed: elapsed, quiet: quiet, jitReady: ready, active: active, asking: asking)
        }
        expect(step(0, ready: true) == .wait, "Not Now can be read, even with JIT on at once")
        expect(step(3, ready: true) == .start, "then the Mac starts")
        expect(step(60) == .wait, "it waits while JIT is on its way")
        expect(step(11, quiet: 11) == .wait && step(12, quiet: 12) == .giveUp, "it gives up when nothing turns JIT on")
        expect(step(60, quiet: 1) == .wait, "but not right after coming back from the VPN app")
        expect(step(60, ready: true, active: false) == .wait, "it doesn't start while the VPN app is in front")
        expect(step(60, active: false) == .wait, "nor give up")
        expect(step(4, ready: true, asking: true) == .giveUp, "a question of iDream's comes first")
        expect(step(180) == .giveUp, "it doesn't wait for ever")
    }

    static func optionTab() {
        let shift: UInt8 = 0xe1, option: UInt8 = 0xe2, command: UInt8 = 0xe3, rightOption: UInt8 = 0xe6, rightCommand: UInt8 = 0xe7
        let tab: UInt8 = 0x2b, space: UInt8 = 0x2c, a: UInt8 = 0x04
        /// Presses keys, then lets go of all that is still held, and says what the Mac heard. Nothing may stay down in it.
        func mac(_ presses: [(UInt8, Bool)], enabled: Bool = true) -> [String] {
            var keys = OptionTab(), held: [UInt8] = [], down = Set<UInt8>(), heard: [String] = []
            func tell(_ usage: UInt8, _ isDown: Bool) {
                for event in keys.events(usage, down: isDown, enabled: enabled) {
                    if event.down { down.insert(event.usage) } else { down.remove(event.usage) }
                    heard.append(String(event.usage, radix: 16) + (event.down ? "+" : "-"))
                }
            }
            for (usage, isDown) in presses {
                if isDown { held.append(usage) } else { held.removeAll { $0 == usage } }
                tell(usage, isDown)
            }
            for usage in held { tell(usage, false) }
            expect(down.isEmpty, "nothing stays down after \(heard)")
            return heard
        }
        expect(mac([(option, true), (tab, true), (tab, false), (option, false)]) == ["e2+", "e3+", "e2-", "2b+", "2b-", "e3-"], "⌥Tab is ⌘Tab")
        expect(mac([(option, true), (tab, true), (tab, false), (tab, true), (tab, false), (option, false)])
               == ["e2+", "e3+", "e2-", "2b+", "2b-", "2b+", "2b-", "e3-"], "Tab again goes on in the app switcher")
        expect(mac([(option, true), (space, true), (space, false), (option, false)]) == ["e2+", "e3+", "e2-", "2c+", "2c-", "e3-"], "⌥Space is ⌘Space")
        expect(mac([(rightOption, true), (tab, true), (tab, false), (rightOption, false)]) == ["e6+", "e7+", "e6-", "2b+", "2b-", "e7-"], "the right Option too")
        expect(mac([(option, true), (shift, true), (tab, true), (tab, false), (shift, false), (option, false)])
               == ["e2+", "e1+", "e3+", "e2-", "2b+", "2b-", "e1-", "e3-"], "with Shift it goes back")
        expect(mac([(option, true), (a, true), (a, false), (option, false)]) == ["e2+", "4+", "4-", "e2-"], "⌥A stays ⌥A")
        expect(mac([(tab, true), (tab, false)]) == ["2b+", "2b-"], "Tab stays Tab")
        expect(mac([(command, true), (option, true), (tab, true), (tab, false), (option, false), (command, false)])
               == ["e3+", "e2+", "2b+", "2b-", "e2-", "e3-"], "with Command held it stays as it is")
        expect(mac([(rightCommand, true), (tab, true)]) == ["e7+", "2b+", "e7-", "2b-"], "⌘Tab, if it ever comes, is ⌘Tab")
        expect(mac([(option, true), (tab, true), (tab, false), (option, false)], enabled: false) == ["e2+", "2b+", "2b-", "e2-"], "off, ⌥Tab stays ⌥Tab")
        // iPadOS takes over in the middle (releaseAll): the keys are let go in any order, and nothing stays down.
        _ = mac([(option, true), (rightOption, true), (tab, true)])
        _ = mac([(tab, true), (option, true), (space, true)])
    }
}
