import Foundation

/// The setup that a new Mac does by itself: the iPad's time zone and location, native touch, the clipboard and shared
/// folder, and no automatic macOS updates (tools/idream-setup.sh). Right after macOS is installed, and before its first
/// start, two small files go on the Mac's disk (host/apfs_add.c) that make macOS fetch that script from iDream at every
/// start. A Mac without them gets the same with one command in Terminal.
enum MacSetup {
    static let command = "curl -fsS http://10.0.2.4/.idream/setup | sudo sh"

    /// Whatever macOS asks its touchscreen for, fingers stay the pointer as long as this is set (SessionView.followSetup).
    @MainActor static var touchWaits = false

    /// Puts the two files on a Mac that was just installed and has never started. nil when they are there; otherwise
    /// the disk is as it was, and this says why.
    static func addToNewMac(disk: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            var why = [CChar](repeating: 0, count: 256)
            return henge_disk_add_setup(disk.path, &why, why.count) == 0 ? nil : String(cString: why)
        }.value
    }

    /// Before a Mac starts: takes back what an interrupted `addToNewMac` left half written. nil when the disk is whole.
    static func recover(disk: URL) -> String? {
        var why = [CChar](repeating: 0, count: 256)
        return henge_disk_recover_setup(disk.path, &why, why.count) == 0 ? nil : String(cString: why)
    }

    /// The same before anything else is done with the Mac's disk: a copy of a half written one would have no undo file.
    static func makeWhole(disk: URL) throws {
        guard let why = recover(disk: disk) else { return }
        throw NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: L10n.format("The Mac's disk could not be put back in order after an interrupted change, so nothing was done with it: %@", why)])
    }

    /// What the running Mac said last, and nil as long as it has said nothing.
    static func report() -> Report? {
        guard let text = henge_share_setup_status() else { return nil }
        defer { free(text) }
        return Report(String(cString: text))
    }

    /// Lines of "key: value" from the script.
    struct Report: Equatable {
        private(set) var values: [String: String] = [:]

        init(_ text: String) {
            for line in text.split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { values[String(line[..<colon])] = value }
            }
        }

        subscript(key: String) -> String? { values[key] }

        /// macOS took the touchscreen for the Mac's own screen since it started. On a Mac where it is `known` to, it
        /// needs no more than macOS not saying no (UNSURE: its log had nothing to say, tools/native-touch.sh).
        func touchWorks(known: Bool) -> Bool {
            guard let touch = values["touch"] else { return false }
            return touch.hasPrefix("PASS") || known && touch.hasPrefix("UNSURE")
        }

        /// What to show, in this order.
        var rows: [(name: String, value: String)] {
            [("setup", "Status"), ("timezone", "Time Zone"), ("location", "Location"), ("touch", "Native Touch"),
             ("agent", "Clipboard & Shared Folder"), ("updates", "macOS Updates")].compactMap { key, name in
                values[key].map { (name, $0) }
            }
        }
    }
}
