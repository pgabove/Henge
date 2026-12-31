import Foundation

@main
struct MacOSCatalogTests {
    static func expect(_ ok: Bool, _ what: String) {
        if ok { return }
        print("FAIL: \(what)")
        exit(1)
    }

    static func plist(_ machine: String, _ entries: [(String, String, String)]) -> Data {
        var builds: [String: Any] = [:]
        for (build, version, url) in entries {
            builds[build] = ["Restore": ["BuildVersion": build, "ProductVersion": version, "FirmwareURL": url]]
        }
        let root: [String: Any] = ["MobileDeviceSoftwareVersionsByVersion": ["1": ["MobileDeviceSoftwareVersions": [machine: builds]]]]
        return try! PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    static func main() async {
        let good = "https://updates.cdn-apple.com/2027WinterFCS/abc/UniversalMac_27.4_26E5010_Restore.ipsw"
        let old = "https://updates.cdn-apple.com/2026FallFCS/abc/UniversalMac_27.3.1_26C91_Restore.ipsw"
        let both = MacOSCatalog.newest(in: plist("VirtualMac2,1", [("26C91", "27.3.1", old), ("26E5010", "27.4", good)]))
        expect(both?.build == "26E5010" && both?.version == "27.4" && both?.url.absoluteString == good, "the newest build is taken")
        let teens = MacOSCatalog.newest(in: plist("VirtualMac2,1", [
            ("26C91", "27.3.1", old),
            ("26C100", "27.3.2", "https://updates.cdn-apple.com/x/UniversalMac_27.3.2_26C100_Restore.ipsw")]))
        expect(teens?.build == "26C100", "builds are compared as numbers")
        expect(MacOSCatalog.newest(in: plist("Mac16,1", [("26C91", "27.3.1", old)])) == nil, "an image for another Mac is not taken")
        expect(MacOSCatalog.newest(in: Data("no plist".utf8)) == nil, "an answer that is no list is ignored")
        for bad in ["https://example.com/UniversalMac_27.4_26E5010_Restore.ipsw",
                    "https://updates.cdn-apple.com.example.com/UniversalMac_27.4_26E5010_Restore.ipsw",
                    "https://user@updates.cdn-apple.com/UniversalMac_27.4_26E5010_Restore.ipsw",
                    "ftp://updates.cdn-apple.com/UniversalMac_27.4_26E5010_Restore.ipsw",
                    "https://updates.cdn-apple.com/UniversalMac_27.4_26E5010_Restore.ipsw?x=1",
                    "https://updates.cdn-apple.com/UniversalMac_27.3.1_26C91_Restore.ipsw",
                    "https://updates.cdn-apple.com/other.pkg"] {
            expect(MacOSCatalog.acceptedURL(bad, build: "26E5010") == nil, "refused: \(bad)")
        }
        expect(MacOSCatalog.acceptedURL(good.replacingOccurrences(of: "https", with: "http"), build: "26E5010")?.absoluteString == good,
               "http becomes https")
        expect(MacOSCatalog.acceptedURL(good, build: "../26E5010") == nil, "a build that could leave its folder is refused")

        let suite = UserDefaults(suiteName: "idream-catalog-test-\(getpid())")!
        expect(MacOSCatalog.saved(suite) == nil, "nothing saved at first")
        MacOSCatalog.save(both!, to: suite)
        expect(MacOSCatalog.saved(suite) == both, "what was saved comes back")
        suite.removePersistentDomain(forName: "idream-catalog-test-\(getpid())")
        print("test_macos_catalog: all pass")

        // What Apple says today: shown, never a failure (the network may be away).
        if let (data, _) = try? await URLSession.shared.data(from: MacOSCatalog.address) {
            print("Apple's list now (\(data.count) bytes): \(MacOSCatalog.newest(in: data).map { "\($0.version) (\($0.build)) \($0.url)" } ?? "nothing found in it")")
        } else {
            print("Apple's list now: no answer")
        }
    }
}
