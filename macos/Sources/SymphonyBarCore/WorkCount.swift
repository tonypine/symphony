import Foundation

/// The work a build does that its speed tests judge in place of its time (TP-1599): dates read from text, the ones a
/// formatter had to read, date formatters made, and dates formatted. A test counts what one build does on its own
/// thread with `counting(_:)`; load on the machine moves how long a build takes, never these counts.
///
/// Counted in debug builds only, the ones tests run: in a release build `note(_:)` is empty and `counting(_:)` counts
/// nothing.
public struct WorkCount: Equatable, CustomStringConvertible {
    public var datesParsed = 0
    public var datesParsedByFormatter = 0
    public var formattersMade = 0
    public var datesFormatted = 0

    public init(datesParsed: Int = 0, datesParsedByFormatter: Int = 0, formattersMade: Int = 0, datesFormatted: Int = 0) {
        self.datesParsed = datesParsed
        self.datesParsedByFormatter = datesParsedByFormatter
        self.formattersMade = formattersMade
        self.datesFormatted = datesFormatted
    }

    public var description: String {
        "\(datesParsed) dates parsed (\(datesParsedByFormatter) by a formatter), \(formattersMade) formatters made, "
            + "\(datesFormatted) dates formatted"
    }

    /// `body`'s result, and the work it did on the calling thread. Work on other threads, another test's included,
    /// isn't counted.
    public static func counting<T>(_ body: () throws -> T) rethrows -> (T, WorkCount) {
        #if DEBUG
            let box = Box()
            let dictionary = Thread.current.threadDictionary
            let outer = dictionary[key]
            dictionary[key] = box
            defer { dictionary[key] = outer }
            let result = try body()
            return (result, box.count)
        #else
            return (try body(), WorkCount())
        #endif
    }

    /// Counts one piece of work, when the calling thread is counting.
    @inline(__always)
    static func note(_ work: WritableKeyPath<WorkCount, Int>) {
        #if DEBUG
            (Thread.current.threadDictionary[key] as? Box)?.count[keyPath: work] += 1
        #endif
    }

    #if DEBUG
        private final class Box {
            var count = WorkCount()
        }

        private static let key = "SymphonyBarCore.WorkCount"
    #endif
}
