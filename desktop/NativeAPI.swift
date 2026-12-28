import Cocoa

typealias Record = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func text(_ key: String, _ fallback: String = "") -> String { self[key] as? String ?? fallback }
    func flag(_ key: String) -> Bool { self[key] as? Bool == true }
    func number(_ key: String) -> Int { (self[key] as? NSNumber)?.intValue ?? 0 }
    func records(_ key: String) -> [Record] { self[key] as? [Record] ?? [] }
    func record(_ key: String) -> Record { self[key] as? Record ?? [:] }
}

func joinedPath(_ base: String, _ name: String) -> String {
    (base == "/" ? "" : base) + "/" + name
}
func parentPath(_ path: String) -> String {
    "/" + path.split(separator: "/").dropLast().joined(separator: "/")
}
func formatBytes(_ value: Any?) -> String {
    guard let number = value as? NSNumber else { return "—" }
    return ByteCountFormatter.string(fromByteCount: number.int64Value, countStyle: .file)
}
func formatDate(_ value: Any?) -> String {
    guard let number = value as? NSNumber else { return "—" }
    return Date(timeIntervalSince1970: number.doubleValue).formatted(date: .abbreviated, time: .omitted)
}
func jsonString(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
          let result = String(data: data, encoding: .utf8) else { return "" }
    return result
}
func queryPath(_ endpoint: String, _ params: [String: String]) -> String {
    var components = URLComponents()
    components.path = endpoint
    components.queryItems = params.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    return components.string ?? endpoint
}
func finderFilePaths(_ pasteboard: NSPasteboard) -> [String] {
    (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? [])
        .compactMap { ($0 as? URL)?.path }
}

final class NativeAPI {
    let endpoint: URL?
    private let token: String?
    init(endpoint: URL? = nil, token: String? = nil) {
        self.endpoint = endpoint
        self.token = token
    }
    func call(_ path: String, _ body: Record? = nil, completion: @escaping (Record) -> Void) {
        if NativeRouter.shared.handle(path, body: body, completion: completion) {
            return
        }
        DispatchQueue.main.async {
            completion(["error": "Unsupported native engine endpoint: \(path)"])
        }
    }
}

func nativeButton(_ title: String, target: AnyObject?, action: Selector?) -> NSButton {
    let button = NSButton(title: title, target: target, action: action)
    button.bezelStyle = .rounded
    return button
}
func horizontalStack(_ views: [NSView], spacing: CGFloat = 7) -> NSStackView {
    let stack = NSStackView(views: views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = spacing
    return stack
}
func flexibleSpace() -> NSView {
    let view = NSView()
    view.setContentHuggingPriority(.defaultLow, for: .horizontal)
    return view
}


struct PublicDroidBridgeRelease: Decodable {
    let tagName: String
    let draft: Bool
    let prerelease: Bool
    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case draft, prerelease
    }
}

struct ReleaseVersion: Comparable, CustomStringConvertible {
    let parts: [Int]
    init?(_ text: String) {
        let version = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) }),
              let major = Int(components[0]), let minor = Int(components[1]), let patch = Int(components[2]),
              major >= 0, minor >= 0, patch >= 0,
              [major, minor, patch].map(String.init).joined(separator: ".") == version else { return nil }
        parts = [major, minor, patch]
    }
    var description: String { parts.map(String.init).joined(separator: ".") }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}
