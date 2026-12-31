import Foundation

@main
struct MacUpdateTests {
    static func expect(_ ok: Bool, _ what: String) {
        if ok { return }
        print("FAIL: \(what)")
        exit(1)
    }

    static func main() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("idream-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let disk = folder.appendingPathComponent("disk.img"), aux = folder.appendingPathComponent("auxiliary.bin")
        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        func names() -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

        try write("disk 1", disk)
        try write("aux 1", aux)
        try MacUpdate.keep(in: folder)
        expect(MacUpdate.hasKept(in: folder), "the Mac is kept")
        try write("disk 2", disk)
        try write("aux 2", aux)
        try MacUpdate.keep(in: folder) // again: the first copy stays
        try MacUpdate.goBack(in: folder)
        expect(read(disk) == "disk 1" && read(aux) == "aux 1", "both files go back")
        expect(names() == ["auxiliary.bin", "disk.img"], "nothing is left behind: \(names())")

        try MacUpdate.keep(in: folder)
        try write("disk 3", disk)
        try MacUpdate.removeKept(in: folder)
        expect(read(disk) == "disk 3" && names() == ["auxiliary.bin", "disk.img"], "the update stays, the copy goes")

        do {
            try MacUpdate.goBack(in: folder)
            expect(false, "going back with no copy is refused")
        } catch {}
        expect(read(disk) == "disk 3", "and changes nothing")

        try fm.removeItem(at: aux)
        do {
            try MacUpdate.keep(in: folder)
            expect(false, "half a Mac is not kept")
        } catch {}
        expect(names() == ["disk.img"], "and leaves no half copy: \(names())")
        print("test_mac_update: all pass")
    }
}
