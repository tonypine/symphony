import Foundation

/// Install the network fence…: the one administrator prompt that puts the network fence of a Mac's job VMs (softnet, which
/// the Mac's agent fetched and checked) where tart runs it, root's with its set-user-ID bit. The agent can't (that needs
/// root), and never Homebrew's copy: a set-user-ID root program its person's own programs can overwrite would let any of
/// them become root. So the copy goes in root's folders, is checked against the digest the agent reported before the bit
/// is set, and is removed when it doesn't match.
///
/// The fetched program's path comes from the agent's report, read through the engine: it is never trusted. One that is
/// not absolute, or holds a quote, a backslash or a control character, is refused before any script is made; the rest is
/// quoted for the shell and again for AppleScript.
public enum InfrastructureFenceInstall {
    /// Where the fence is installed, as the Mac's agent looks for it (`jobvm.FenceFolder`).
    public static let parentFolder = "/Library/Application Support/Symphony"
    public static let folder = parentFolder + "/bin"
    public static let program = folder + "/softnet"

    public static let title = "Install the network fence…"
    /// The administrator prompt's own words; macOS adds its request for the password.
    public static let prompt = "Symphony wants to install the network fence for its job VMs."
    /// What a person's Cancel in the prompt answers: nothing failed.
    public static let cancelled = -128

    /// Why no script is made.
    public enum Refusal: Error, Equatable {
        case notAbsolute
        case unsafeCharacter
        case notADigest

        public var message: String {
            switch self {
            case .notAbsolute: "The fetched fence's path is not absolute."
            case .unsafeCharacter: "The fetched fence's path holds a character it can't be installed from."
            case .notADigest: "The fetched fence's digest is not a SHA-256."
            }
        }
    }

    /// The shell steps, run as root: the folders root's and open to read, the program copied under a name of its own, its
    /// SHA-256 checked against `sha256` (removed when it differs), then root's with its set-user-ID bit and moved in place.
    public static func shellScript(source: String, sha256: String) throws -> String {
        guard source.hasPrefix("/") else { throw Refusal.notAbsolute }
        guard source.unicodeScalars.allSatisfy(isSafe) else { throw Refusal.unsafeCharacter }
        guard sha256.count == 64, sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw Refusal.notADigest }
        let copy = folder + "/.softnet.installing"
        return [
            "set -eu",
            "/bin/mkdir -p \(quoted(folder))",
            "/usr/sbin/chown root:wheel \(quoted(parentFolder)) \(quoted(folder))",
            "/bin/chmod 755 \(quoted(parentFolder)) \(quoted(folder))",
            "/bin/rm -f \(quoted(copy))",
            "/bin/cp \(quoted(source)) \(quoted(copy))",
            "/usr/sbin/chown root:wheel \(quoted(copy))",
            "/bin/chmod 755 \(quoted(copy))",
            "sum=$(/usr/bin/shasum -a 256 \(quoted(copy)) | /usr/bin/cut -d ' ' -f 1)",
            "if [ \"$sum\" != \(quoted(sha256)) ]; then /bin/rm -f \(quoted(copy)); echo 'The copied fence is not the one the agent checked.' >&2; exit 1; fi",
            "/bin/chmod 4755 \(quoted(copy))",
            "/bin/mv -f \(quoted(copy)) \(quoted(program))",
        ].joined(separator: "\n")
    }

    /// The AppleScript that runs `shellScript` in one administrator prompt.
    public static func appleScript(source: String, sha256: String) throws -> String {
        let script = try shellScript(source: source, sha256: sha256)
        return "do shell script \(appleScriptString(script)) with prompt \(appleScriptString(prompt)) with administrator privileges"
    }

    /// `text` in single quotes for the shell; a single quote in it ends the quotes, is escaped, and opens them again.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// `text` as an AppleScript string literal: its backslashes, quotes and line ends escaped.
    static func appleScriptString(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + escaped + "\""
    }

    /// A character a path may hold here: no quote, no backslash, no control character.
    private static func isSafe(_ scalar: Unicode.Scalar) -> Bool {
        !["'", "\"", "\\", "`"].contains(scalar) && !CharacterSet.controlCharacters.contains(scalar) && scalar.value != 0x7F
    }
}

/// Runs an AppleScript, on a queue of its own so the window keeps drawing while the administrator prompt is up: nil when it
/// ran, else AppleScript's error number and message.
public enum InfrastructureAppleScript {
    private static let queue = DispatchQueue(label: "com.tonypine.symphony.applescript")

    public static func run(_ source: String) async -> (number: Int, message: String)? {
        await withCheckedContinuation { continuation in
            queue.async {
                var error: NSDictionary?
                NSAppleScript(source: source)?.executeAndReturnError(&error)
                guard let error else { return continuation.resume(returning: nil) }
                let number = error[NSAppleScript.errorNumber] as? Int ?? 0
                let message = error[NSAppleScript.errorMessage] as? String ?? "AppleScript error \(number)"
                continuation.resume(returning: (number, message))
            }
        }
    }
}
