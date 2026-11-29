// The unit tests' few helpers. Each check names the user stories it's for (STORIES.md), so Tests/stories.py can
// tell which stories its checks cover and whether they passed.
import Foundation

var unitFailures = 0
var unitChecks = 0

/// One check: PASS or FAIL, the IDs of the stories it's for ("LK-11", or several: "LK-11 UL-05"), and what it
/// shows. A check that throws fails.
func expect(_ stories: String, _ what: String, _ ok: @autoclosure () throws -> Bool) {
    unitChecks += 1
    let passed = (try? ok()) ?? false
    print("\(passed ? "PASS" : "FAIL")  [\(stories)] \(what)")
    if !passed { unitFailures += 1 }
}

/// The code of the FileKeyError `body` throws: nil if it throws none, "other" for another kind of error.
func errorCode(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let e as FileKeyError {
        return e.code
    } catch {
        return "other"
    }
}

/// The FileKeyError `body` throws, if it throws one.
func fileKeyError(_ body: () throws -> Void) -> FileKeyError? {
    do {
        try body()
        return nil
    } catch let e as FileKeyError {
        return e
    } catch {
        return nil
    }
}

/// A new, empty folder for one test, inside the run's own temp folder (Tests/unit.sh removes it after).
func scratchFolder(_ name: String) -> URL {
    let base = ProcessInfo.processInfo.environment["FK_UNIT_TMP"] ?? NSTemporaryDirectory()
    let url = URL(fileURLWithPath: base).appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
