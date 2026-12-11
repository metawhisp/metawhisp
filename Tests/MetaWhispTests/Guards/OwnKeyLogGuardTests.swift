import XCTest
@testable import MetaWhisp

/// TASK-30 — the user's keys live in the Keychain and never in a log. This scans the app's source: no log call passes
/// a key itself (its length or emptiness may be logged), and a setup prints without its key.
final class OwnKeyLogGuardTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    /// A key variable, not followed by `.count` or `.isEmpty`.
    private static let keyValue = try! NSRegularExpression(
        pattern: #"\b(openaiKey|cerebrasKey|anthropicKey|openrouterKey|aimlapiKey|groqKey|geminiKey|deepgramKey|activeAPIKey|apiKey|setup\.key|chosen\.key)\b(?!\.(count|isEmpty))"#)
    private static let logCall = try! NSRegularExpression(pattern: #"\b(NSLog|print|debugPrint|dump|os_log)\("#)

    /// The code of a log call, over as many lines as it takes: what its strings interpolate stays, their text goes.
    private static func callCode(_ source: [Character], from start: Int) -> String {
        var code = ""
        var depth = 0
        var index = start
        /// The parenthesis depth each open string resumes at.
        var strings: [Int] = []
        var inString = false
        while index < source.count {
            let character = source[index]
            if inString {
                if character == "\\", index + 1 < source.count {
                    if source[index + 1] == "(" {
                        strings.append(depth)
                        depth += 1
                        inString = false
                        code.append(" ")
                    }
                    index += 2
                    continue
                }
                if character == "\"" { inString = false }
                index += 1
                continue
            }
            switch character {
            case "\"":
                inString = true
            case "(":
                depth += 1
                code.append(character)
            case ")":
                depth -= 1
                if let resume = strings.last, resume == depth {
                    strings.removeLast()
                    inString = true
                    code.append(" ")
                } else {
                    code.append(character)
                    if depth == 0 { return code }
                }
            default:
                code.append(character)
            }
            index += 1
        }
        return code
    }

    /// The lines of the log calls that pass a key.
    static func offendingLines(in text: String) -> [Int] {
        let source = Array(text)
        return logCall.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let open = text.distance(from: text.startIndex, to: range.upperBound) - 1
            let code = callCode(source, from: open)
            guard keyValue.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil else { return nil }
            return text[..<range.lowerBound].filter { $0 == "\n" }.count + 1
        }
    }

    /// The scan itself catches a key passed as an argument, interpolated, and on a later line.
    func testTheScanCatchesAKeyInALogCall() {
        XCTAssertEqual(Self.offendingLines(in: #"NSLog("key %@", apiKey)"#), [1])
        XCTAssertEqual(Self.offendingLines(in: #"print("key: \(apiKey)")"#), [1])
        XCTAssertEqual(Self.offendingLines(in: #"print("key: \(mask(settings.activeAPIKey)) end")"#), [1])
        XCTAssertEqual(Self.offendingLines(in: "let a = 1\nNSLog(\"key %@\",\n      settings.activeAPIKey)"), [2])
        XCTAssertEqual(Self.offendingLines(in: #"dump(chosen.key)"#), [1])
    }

    func testTheScanLeavesLengthsAndWordsAlone() {
        XCTAssertEqual(Self.offendingLines(in: #"NSLog("no apiKey, len=%d", apiKey.count)"#), [])
        XCTAssertEqual(Self.offendingLines(in: #"print("apiKey empty: \(apiKey.isEmpty)")"#), [])
        XCTAssertEqual(Self.offendingLines(in: "NSLog(\"done\")\nsend(apiKey)"), [], "a key after the call is not in it")
    }

    func testNoLogCallPassesAKey() throws {
        var scanned = 0
        var offenders: [String] = []
        for folder in ["App", "Services", "Views", "Models", "Helpers"] {
            let walker = try XCTUnwrap(FileManager.default.enumerator(
                at: repoRoot.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in walker where file.pathExtension == "swift" {
                scanned += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                offenders += Self.offendingLines(in: text).map { "\(file.lastPathComponent):\($0)" }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the guard must read the app — path resolution broke")
        XCTAssertEqual(offenders, [], "a log call passes a key")
    }

    func testASetupPrintsWithoutItsKey() {
        let setup = OwnKeySetup(provider: .anthropic, key: "secret-key-0123456789", model: "claude-haiku-5-5")
        XCTAssertFalse("\(setup)".contains("secret"))
        XCTAssertFalse(TextRoute.ownKey(setup).name.contains("secret"))
        XCTAssertFalse(String(reflecting: TextRoute.ownKey(setup)).contains("secret"))
        var dumped = ""
        dump(setup, to: &dumped)
        XCTAssertFalse(dumped.contains("secret"))
    }
}
