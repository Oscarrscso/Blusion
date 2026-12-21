import Foundation

public struct ExtraParam: Sendable, Hashable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

/// Builds `<base>/<resource>/<type>/<id>[/<k>=<v>&<k>=<v>].json`.
public enum AddonRequestBuilder {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let idAllowed = unreserved.union(CharacterSet(charactersIn: ":"))

    public static func url(base: URL, resource: ResourceKind, type: String, id: String, extras: [ExtraParam] = []) -> URL? {
        var path = base.absoluteString
        while path.hasSuffix("/") { path.removeLast() }
        path += "/\(resource.rawValue)/\(encode(type, allowed: unreserved))/\(encode(id, allowed: idAllowed))"
        if !extras.isEmpty {
            let pairs = extras.map { "\(encode($0.name, allowed: unreserved))=\(encode($0.value, allowed: unreserved))" }
            path += "/" + pairs.joined(separator: "&")
        }
        return URL(string: path + ".json")
    }

    private static func encode(_ text: String, allowed: CharacterSet) -> String {
        text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
