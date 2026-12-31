import Foundation

/// Apple's own list of macOS restore images (mesu.apple.com, the one Virtualization.framework asks on a Mac). It names
/// the newest macOS for virtual Macs, so Install shows a new version when Apple releases it, without a new iDream.
enum MacOSCatalog {
    struct Entry: Codable, Equatable {
        let build: String
        let version: String
        let url: URL
        var bytes: Int64?
    }

    static let address = URL(string: "https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml")!
    static let storageKey = "idream.macosCatalog.newest"

    /// The image for the virtual Mac (VirtualMac2,1). Only a restore image on Apple's own download server is taken.
    static func newest(in data: Data) -> Entry? {
        guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        var found: [Entry] = []
        collect(root, under: false, into: &found)
        return found.max { $0.build.compare($1.build, options: .numeric) == .orderedAscending }
    }

    private static func collect(_ node: Any, under virtualMac: Bool, into found: inout [Entry]) {
        guard let dict = node as? [String: Any] else { return }
        if virtualMac, let build = dict["BuildVersion"] as? String, let version = dict["ProductVersion"] as? String,
           let text = dict["FirmwareURL"] as? String, let url = acceptedURL(text, build: build),
           version.range(of: #"^[0-9]{2}(\.[0-9]{1,2}){0,2}$"#, options: .regularExpression) != nil {
            found.append(Entry(build: build, version: version, url: url, bytes: nil))
        }
        for (key, value) in dict { collect(value, under: virtualMac || key == "VirtualMac2,1", into: &found) }
    }

    static func acceptedURL(_ text: String, build: String) -> URL? {
        guard build.range(of: #"^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$"#, options: .regularExpression) != nil,
              var parts = URLComponents(string: text), parts.host == "updates.cdn-apple.com",
              parts.scheme == "https" || parts.scheme == "http",
              parts.user == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.path.hasSuffix("_\(build)_Restore.ipsw") else { return nil }
        parts.scheme = "https"
        return parts.url
    }

    /// The last answer, so the list is whole before the network answers and without it.
    static func saved(_ defaults: UserDefaults = .standard) -> Entry? {
        guard let data = defaults.data(forKey: storageKey),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              acceptedURL(entry.url.absoluteString, build: entry.build) != nil else { return nil }
        return entry
    }

    static func save(_ entry: Entry, to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(entry) { defaults.set(data, forKey: storageKey) }
    }

    /// Asks Apple. Returns true if the newest macOS is another one than before.
    static func refresh() async -> Bool {
        let quiet = URLSession(configuration: .ephemeral)
        defer { quiet.finishTasksAndInvalidate() }
        var request = URLRequest(url: address)
        request.timeoutInterval = 20
        guard let (data, answer) = try? await quiet.data(for: request), (answer as? HTTPURLResponse)?.statusCode == 200,
              var entry = newest(in: data) else { return false }
        let before = saved()
        if let before, before.build == entry.build, before.url == entry.url, before.bytes != nil { return false }
        var head = URLRequest(url: entry.url)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 20
        if let (_, size) = try? await quiet.data(for: head), (size as? HTTPURLResponse)?.statusCode == 200,
           size.expectedContentLength > 1 << 30 { entry.bytes = size.expectedContentLength }
        save(entry)
        return before != entry
    }
}
