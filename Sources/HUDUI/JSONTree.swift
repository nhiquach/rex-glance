import CoreFoundation
import Foundation

public struct JSONTreeNode: Identifiable, Equatable, Sendable {
    public let path: String
    public let label: String
    public let value: String
    public let children: [JSONTreeNode]?
    public var id: String { path }

    public static func parse(_ source: String) throws -> JSONTreeNode {
        let value = try JSONSerialization.jsonObject(with: Data(source.utf8), options: [.fragmentsAllowed])
        return build(value, label: "$", path: "$")
    }

    private static func build(_ value: Any, label: String, path: String) -> JSONTreeNode {
        if let object = value as? [String: Any] {
            let children = object.keys.sorted().map { key in
                build(object[key]!, label: key, path: path + keySelector(key))
            }
            return JSONTreeNode(path: path, label: label, value: "{\(children.count)}", children: children)
        }
        if let array = value as? [Any] {
            let children = array.enumerated().map { index, item in
                build(item, label: "[\(index)]", path: "\(path)[\(index)]")
            }
            return JSONTreeNode(path: path, label: label, value: "[\(children.count)]", children: children)
        }
        let display: String
        switch value {
        case let text as String:
            display = quoted(text)
        case let number as NSNumber:
            display = CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : number.stringValue
        default:
            display = "null"
        }
        return JSONTreeNode(path: path, label: label, value: display, children: nil)
    }

    private static let identifier = try! NSRegularExpression(pattern: #"\A[A-Za-z_$][A-Za-z0-9_$]*\z"#)

    private static func keySelector(_ key: String) -> String {
        if identifier.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil {
            return "." + key
        }
        return "[" + quoted(key) + "]"
    }

    private static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}
