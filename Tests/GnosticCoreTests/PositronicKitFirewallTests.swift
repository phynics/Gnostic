// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation
import Testing

/// Gnostic contains no Runtime and has no PositronicKit dependency (ADR 0021, #883).
///
/// The check is a plain function over file texts, so the seeded cases run through
/// the same code as the repository. A check that stops looking fails the seeded
/// test too.
@Suite("PositronicKit firewall")
struct PositronicKitFirewallTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test("no package, resolved dependency, or import names PositronicKit")
    func repositoryIsClean() throws {
        var files: [String: String] = [:]
        for name in ["Package.swift", "Package.resolved"] {
            files[name] = try String(contentsOf: Self.root.appendingPathComponent(name), encoding: .utf8)
        }
        for directory in ["Sources", "Tests"] {
            let url = Self.root.appendingPathComponent(directory)
            let paths = try #require(FileManager.default.enumerator(atPath: url.path))
            for case let path as String in paths where path.hasSuffix(".swift") {
                files["\(directory)/\(path)"] = try String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
            }
        }
        #expect(files.count > 100, "The check found only \(files.count) files.")
        #expect(Self.violations(in: files) == [])
    }

    @Test("the check finds a dependency and every form of import", arguments: [
        ("Package.swift", #".package(url: "https://github.com/phynics/PositronicKit.git", exact: "7.0.0"),"#),
        ("Package.resolved", #"      "identity" : "positronickit","#),
        ("Sources/GnosticCore/Seeded.swift", "import Foundation\nimport PositronicKit"),
        ("Sources/GnosticHost/Seeded.swift", "@testable import PKContracts"),
        ("Tests/GnosticCoreTests/Seeded.swift", "  @preconcurrency import class PositronicKit.SomeType"),
        ("Sources/GnosticCore/Seeded.swift", "\tpublic import PositronicKit"),
        ("Sources/GnosticHost/Seeded.swift", "@preconcurrency internal import\tPKContracts;"),
        ("Package.swift", #".product(name: "PKContracts", package: "local"),"#),
    ])
    func seededViolationsAreFound(path: String, text: String) {
        #expect(Self.violations(in: [path: text]) == [path])
    }

    private static func violations(in files: [String: String]) -> [String] {
        files.filter { path, text in
            guard path.hasSuffix(".swift"), path != "Package.swift" else {
                return text.lowercased().contains("positronickit") || text.contains(/"PK[A-Z][a-z]/)
            }
            let access: Set<Substring> = ["public", "package", "internal", "fileprivate", "private"]
            return text.split(whereSeparator: \.isNewline).contains { line in
                let words = line.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == ";" })
                guard let keyword = words.firstIndex(of: "import"),
                      words[..<keyword].allSatisfy({ $0.hasPrefix("@") || access.contains($0) }) else { return false }
                return words[keyword...].contains { $0 == "PositronicKit" || $0.hasPrefix("PK") }
            }
        }.keys.sorted()
    }
}
