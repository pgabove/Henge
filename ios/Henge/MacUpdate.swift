import Darwin
import Foundation

/// Updating macOS from inside the virtual Mac. Apple's server signs an update for the Mac that asks for it, so the Mac
/// starts as the plain virtual Mac it is while it updates (henge_vm_set_plain). Before that its disk and auxiliary
/// storage are kept as they are: an update that ends in Recovery is undone by going back to them.
enum MacUpdate {
    static let keptDisk = "disk.before-update.img"
    static let keptAux = "auxiliary.before-update.bin"

    static func hasKept(in folder: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent(keptDisk).path)
            && fm.fileExists(atPath: folder.appendingPathComponent(keptAux).path)
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Henge", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    /// APFS clones: made at once, and they take room only for what changes from then on.
    private static func clone(_ from: URL, to: URL) throws {
        if clonefile(from.path, to.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        let code = errno
        throw failure(code == ENOTSUP || code == EXDEV
            ? "This drive can't keep a copy of the Mac. Move the Mac to the iPad's own storage first."
            : "Could not keep a copy of the Mac: \(String(cString: strerror(code)))")
    }

    static func keep(in folder: URL) throws {
        let disk = folder.appendingPathComponent(keptDisk), aux = folder.appendingPathComponent(keptAux)
        guard !hasKept(in: folder) else { return }
        try removeKept(in: folder)
        do {
            try clone(folder.appendingPathComponent("auxiliary.bin"), to: aux)
            try clone(folder.appendingPathComponent("disk.img"), to: disk)
        } catch {
            try? removeKept(in: folder)
            throw error
        }
    }

    static func removeKept(in folder: URL) throws {
        for name in [keptDisk, keptAux] {
            let path = folder.appendingPathComponent(name).path
            if unlink(path) != 0 && errno != ENOENT { throw failure("Could not remove \(name): \(String(cString: strerror(errno)))") }
        }
    }

    /// Both files go back, or neither: the auxiliary storage names the system on the disk. The kept pair stays
    /// until both are in place, so this can be done again if it is cut short.
    static func goBack(in folder: URL) throws {
        guard hasKept(in: folder) else { throw failure("The copy from before the update is not there.") }
        let pairs = [(keptAux, "auxiliary.bin"), (keptDisk, "disk.img")]
        let staged = pairs.map { folder.appendingPathComponent($0.1 + ".going-back") }
        for s in staged where unlink(s.path) != 0 && errno != ENOENT { throw failure("Could not go back: \(String(cString: strerror(errno)))") }
        do {
            for (pair, s) in zip(pairs, staged) { try clone(folder.appendingPathComponent(pair.0), to: s) }
        } catch {
            staged.forEach { unlink($0.path) }
            throw error
        }
        for (pair, s) in zip(pairs, staged) where rename(s.path, folder.appendingPathComponent(pair.1).path) != 0 {
            throw failure("Could not go back: \(String(cString: strerror(errno))). The copy is kept; try again.")
        }
        try removeKept(in: folder)
    }
}
