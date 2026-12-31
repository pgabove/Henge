import Foundation

/// Settings > Full macOS Focus: an optional mode in which the iPad is there for the Mac alone. It is off until it is
/// turned on, and with it off nothing here changes how iDream works.
///
/// What an app may do about iPadOS is little: it can have a swipe from a screen edge asked for twice, claim some
/// keyboard shortcuts, and start its own work by itself. Leaving the app, Control Center and the Dock can only be
/// switched off by the person, with Guided Access. So the mode does the first three, and shows the way to the fourth.
enum MacFocus {
    static let key = "idream.macFocus"
    static let autoStartKey = "idream.macFocus.autoStart"
    static let optionTabKey = "idream.macFocus.optionTab"
    private static let unfinishedKey = "idream.macFocus.startUnfinished"

    static func isOn(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: key) }

    /// Start macOS When iDream Opens: part of the mode unless it is turned off there.
    static func autoStarts(_ d: UserDefaults = .standard) -> Bool {
        isOn(d) && (d.object(forKey: autoStartKey) as? Bool ?? true)
    }

    /// ⌥Tab and ⌥Space act as ⌘Tab and ⌘Space: part of the mode unless it is turned off there.
    static func sendsOptionTab(_ d: UserDefaults = .standard) -> Bool {
        isOn(d) && (d.object(forKey: optionTabKey) as? Bool ?? true)
    }

    /// Set when a Mac is started by itself, and cleared once macOS is up. Still set at the next launch, it means that
    /// start ended before macOS did: iPadOS closed iDream, or the Mac doesn't start. Trying again by itself could keep
    /// the person out of iDream, so that launch waits for them.
    static func startUnfinished(_ d: UserDefaults = .standard) -> Bool { d.bool(forKey: unfinishedKey) }
    static func noteStart(_ d: UserDefaults = .standard) { d.set(true, forKey: unfinishedKey) }
    static func noteUp(_ d: UserDefaults = .standard) {
        if startUnfinished(d) { d.removeObject(forKey: unfinishedKey) }
    }
}

/// When iDream starts a Mac by itself, as plain rules that can be checked without an iPad.
enum AutoStartPolicy {
    enum Verdict: Equatable {
        case no
        /// It would, but the last one ended before macOS was up: say so and leave it to the person.
        case held
        case go
    }

    /// Asked once, as iDream opens.
    static func verdict(wanted: Bool, sessionOpen: Bool, macReady: Bool, busy: Bool, lastUnfinished: Bool) -> Verdict {
        guard wanted, !sessionOpen, macReady, !busy else { return .no }
        return lastUnfinished ? .held : .go
    }

    enum Step: Equatable { case wait, start, giveUp }

    /// Not Now is on the screen for at least this long, also when JIT is ready at once.
    static let shownAtLeast: TimeInterval = 3
    /// JIT neither on nor on its way for this long with iDream in front: it isn't set up, or its helper failed.
    static let jitGrace: TimeInterval = 12
    static let limit: TimeInterval = 180

    /// Asked again and again while a Mac is about to start. `quiet`: how long iDream has been in front with JIT neither on
    /// nor on its way. `asking`: something of iDream's needs an answer first.
    static func step(elapsed: TimeInterval, quiet: TimeInterval, jitReady: Bool, active: Bool, asking: Bool) -> Step {
        if asking || elapsed >= limit { return .giveUp }
        guard active else { return .wait }
        if jitReady { return elapsed >= shownAtLeast ? .start : .wait }
        return quiet >= jitGrace ? .giveUp : .wait
    }
}

/// iPadOS keeps ⌘Tab and ⌘Space for itself, so an app never hears of them. On a hardware keyboard ⌥Tab and ⌥Space take
/// their place in the Mac: from that Tab or Space on, the Option key is Command, until it is let go (which is also how
/// macOS's app switcher closes). Keys are USB HID usages.
struct OptionTab {
    struct Event: Equatable {
        let usage: UInt8
        let down: Bool
        init(_ usage: UInt8, _ down: Bool) { self.usage = usage; self.down = down }
    }

    private static let command: [UInt8: UInt8] = [0xe2: 0xe3, 0xe6: 0xe7] // left and right Option to Command
    private static let tabAndSpace: Set<UInt8> = [0x2b, 0x2c]
    private static let controlAndCommand: Set<UInt8> = [0xe0, 0xe3, 0xe4, 0xe7]

    private var held: Set<UInt8> = []
    private var standingIn: Set<UInt8> = [] // the Option keys the Mac has as Command

    /// What the Mac is told for a key that goes down or up.
    mutating func events(_ usage: UInt8, down: Bool, enabled: Bool) -> [Event] {
        guard down else {
            held.remove(usage)
            if standingIn.remove(usage) != nil, let stand = Self.command[usage] { return [Event(stand, false)] }
            return [Event(usage, false)]
        }
        held.insert(usage)
        let options = held.filter { Self.command[$0] != nil }.sorted()
        guard enabled, Self.tabAndSpace.contains(usage), standingIn.isEmpty, !options.isEmpty,
              held.isDisjoint(with: Self.controlAndCommand) else { return [Event(usage, true)] }
        standingIn = Set(options)
        // Command goes down before Option comes up: an Option key tapped on its own means something to some Mac apps.
        var out: [Event] = []
        for option in options { if let stand = Self.command[option] { out.append(Event(stand, true)) } }
        for option in options { out.append(Event(option, false)) }
        out.append(Event(usage, true))
        return out
    }
}
