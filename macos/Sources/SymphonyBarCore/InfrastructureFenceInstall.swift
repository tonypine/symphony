import Foundation

/// Install the network fence…: the one administrator prompt that puts the network fence of a Mac's job VMs (softnet, which
/// the Mac's agent fetched and checked) where tart runs it, root's with its set-user-ID bit. The agent can't (that needs
/// root), and never Homebrew's copy: a set-user-ID root program its person's own programs can overwrite would let any of
/// them become root. So the copy goes in root's folders, which must be real folders and no links (a link at a folder's
/// name ends the install before anything is made), is checked against the
/// digest the agent reported before the bit is set, and is removed when it doesn't match.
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

    /// The shell steps, run as root. Each of the two folders, the parent before `bin`, is first refused when a link or
    /// something else than a folder is at its name (root's `mkdir -p` would follow a link and make folders in someone
    /// else's), then made, checked again to be a real folder, and made root's and open to read: nobody but root can
    /// change `bin`, or what is at its name, once the parent is root's. Then the program in place is checked to be a file
    /// or absent, and the name the copy takes to hold no folder. Only then is anything copied: the program under that
    /// name, its SHA-256 checked against `sha256` (removed when it differs), then root's with its set-user-ID bit and
    /// moved in place.
    public static func shellScript(source: String, sha256: String) throws -> String {
        guard source.hasPrefix("/") else { throw Refusal.notAbsolute }
        guard source.unicodeScalars.allSatisfy(isSafe) else { throw Refusal.unsafeCharacter }
        guard sha256.count == 64, sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw Refusal.notADigest }
        let copied = [
            refusalUnlessFileOrAbsent(program),
            refusalIfFolder(copy),
            "/bin/rm -f \(quoted(copy))",
            "/bin/cp \(quoted(source)) \(quoted(copy))",
            "/usr/sbin/chown -h root:wheel \(quoted(copy))",
            "/bin/chmod 755 \(quoted(copy))",
            "sum=$(/usr/bin/shasum -a 256 \(quoted(copy)) | /usr/bin/cut -d ' ' -f 1)",
            "if [ \"$sum\" != \(quoted(sha256)) ]; then /bin/rm -f \(quoted(copy)); echo 'The copied fence is not the one the agent checked.' >&2; exit 1; fi",
            "/bin/chmod 4755 \(quoted(copy))",
            "/bin/mv -f \(quoted(copy)) \(quoted(program))",
        ]
        return (["set -eu"] + rootsFolder(parentFolder) + rootsFolder(folder) + copied).joined(separator: "\n")
    }

    /// The name the program is copied under, in `bin`, until it is checked.
    static let copy = folder + "/.softnet.installing"

    /// The steps that leave `path` a real folder of root's, open to read, or end the install: no folder is made before
    /// its name is known to hold no link.
    static func rootsFolder(_ path: String) -> [String] {
        [
            refusalUnlessFolderOrAbsent(path),
            makingFolder(path),
            refusalUnlessFolder(path),
            "/usr/sbin/chown -h root:wheel \(quoted(path))",
            "/bin/chmod -h 755 \(quoted(path))",
        ]
    }

    /// The step that makes the folder `path` in its parent, which is there, or ends the install saying it could not.
    static func makingFolder(_ path: String) -> String {
        "[ -d \(quoted(path)) ] || /bin/mkdir \(quoted(path)) || { echo \(quoted("The folder \(path) could not be made.")) >&2; exit 1; }"
    }

    /// What the name the copy takes says when a folder is there, which is not removed.
    static func aFolder(_ path: String) -> String {
        "\(path) is a folder, so the network fence is not installed: remove it and install again."
    }

    /// What a folder the fence goes through says when it is a link or no folder.
    static func notAFolder(_ path: String) -> String {
        "\(path) is a link or not a folder, so the network fence is not installed into it: remove it and install again."
    }

    /// What the installed program's place says when something other than a file is there.
    static func notAFile(_ path: String) -> String {
        "\(path) is a link or not a file, so the network fence is not installed over it: remove it and install again."
    }

    /// The step that ends the install, saying why, unless `path` is a folder and no link to one.
    static func refusalUnlessFolder(_ path: String) -> String {
        "if [ -L \(quoted(path)) ] || [ ! -d \(quoted(path)) ]; then echo \(quoted(notAFolder(path))) >&2; exit 1; fi"
    }

    /// The step that ends the install, saying why, unless `path` is a folder and no link to one, or nothing is there: what
    /// comes before the folder is made.
    static func refusalUnlessFolderOrAbsent(_ path: String) -> String {
        "if [ -L \(quoted(path)) ] || { [ -e \(quoted(path)) ] && [ ! -d \(quoted(path)) ]; }; then echo \(quoted(notAFolder(path))) >&2; exit 1; fi"
    }

    /// The step that ends the install, saying why, when `path` is a folder: `rm -f` removes a file or a link there, and
    /// would end at a folder with its own error.
    static func refusalIfFolder(_ path: String) -> String {
        "if [ ! -L \(quoted(path)) ] && [ -d \(quoted(path)) ]; then echo \(quoted(aFolder(path))) >&2; exit 1; fi"
    }

    /// The step that ends the install, saying why, unless `path` is a file and no link, or nothing is there.
    static func refusalUnlessFileOrAbsent(_ path: String) -> String {
        "if [ -L \(quoted(path)) ] || { [ -e \(quoted(path)) ] && [ ! -f \(quoted(path)) ]; }; then echo \(quoted(notAFile(path))) >&2; exit 1; fi"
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
