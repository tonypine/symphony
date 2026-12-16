import Foundation

/// Why a block of settings can't be read or changed by editing its lines.
public enum SettingsYAMLError: LocalizedError, Equatable {
    /// A key on the path holds an inline value (for example `verification: {enabled: true}`) instead of an indented block.
    case notABlock(String)
    /// A key holds something Settings can't read, such as a time that isn't a whole number.
    case unreadable(key: String, value: String)

    public var errorDescription: String? {
        switch self {
        case .notABlock(let key):
            return "`\(key):` in symphony.yml is not an indented block. Change its settings by hand."
        case let .unreadable(key, value):
            return "`\(key): \(value)` in symphony.yml can't be read here. Change it by hand."
        }
    }
}

/// Reads and writes a block of settings (`verification.dev_server`) in the text of a `symphony.yml` by its lines, so the
/// rest of the file stays as it is.
enum SettingsYAML {
    static let emptyMaps: Set<String> = ["{}", "~", "null", "Null", "NULL"]

    // MARK: Reading

    /// The lines under `path`, or nil when a key on it is missing, `{}` or null.
    static func block(_ path: [String], in document: Document) throws -> Range<Int>? {
        var range = document.all
        for name in path {
            guard let key = document.child(name, in: range) else { return nil }
            let value = ValueLine(key.rest).value
            if value.isEmpty {
                range = document.children(of: key)
            } else if emptyMaps.contains(value) {
                return nil
            } else {
                throw SettingsYAMLError.notABlock(name)
            }
        }
        return range
    }

    /// A plain, `"double-quoted"` or `'single-quoted'` YAML scalar's text.
    static func scalar(_ text: String, key: String) throws -> String {
        if text.count >= 2, text.hasPrefix("'"), text.hasSuffix("'") {
            return String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        guard text.hasPrefix("\"") else { return text }
        var result = ""
        var escaped = false
        for character in text.dropFirst() {
            if escaped {
                switch character {
                case "\"", "\\", "/": result.append(character)
                case "n": result.append("\n")
                case "t": result.append("\t")
                default: throw SettingsYAMLError.unreadable(key: key, value: text)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                return result
            } else {
                result.append(character)
            }
        }
        throw SettingsYAMLError.unreadable(key: key, value: text)
    }

    // MARK: Writing

    /// `value` as a double-quoted YAML string, so a value such as `yes`, `8090` or `a: b` stays text.
    static func quoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"" + escaped + "\""
    }

    /// The text with a `{}` or null section on `path` turned into an empty block, so keys can go under it.
    static func opening(_ path: [String], in yaml: String) throws -> String {
        var document = Document(yaml)
        var range = document.all
        for name in path {
            guard let key = document.child(name, in: range) else { break }
            let value = ValueLine(key.rest).value
            if emptyMaps.contains(value) {
                document.lines[key.index] = String(repeating: " ", count: key.indent) + name + ":"
            } else if !value.isEmpty {
                throw SettingsYAMLError.notABlock(name)
            }
            range = document.children(of: key)
        }
        return document.text
    }

    /// Reports an inline section above a setting as a `SettingsYAMLError`.
    static func blockSection<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch MaxConcurrentAgentsError.notABlock(let key) {
            throw SettingsYAMLError.notABlock(key)
        }
    }
}
