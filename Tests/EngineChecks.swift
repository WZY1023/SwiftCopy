import Foundation
import Darwin

struct AssertionFailure: Error { let text: String }

@main
struct EngineChecks {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw AssertionFailure(text: "Missing fixture parent") }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func child(_ parent: URL, _ name: String) -> URL { parent.appendingPathComponent(name) }
        func folder(_ name: String, in parent: URL) throws -> URL {
            let url = child(parent, name)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        func write(_ content: String, to url: URL) throws { try Data(content.utf8).write(to: url) }
        func contents(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
        func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            if try !condition() { throw AssertionFailure(text: message) }
        }
        func expectFailure(_ label: String, _ work: () throws -> Void) throws {
            do { try work() } catch is CopyIssue { return }
            throw AssertionFailure(text: label)
        }

        let source = try folder("原始资料", in: root)
        let target = try folder("target", in: root)
        let recycled = try folder("recycled", in: root)
        let sourceNested = try folder("nested", in: source)
        _ = try folder("empty", in: source)
        let data = child(sourceNested, "some file #🌿.txt")
        let hidden = child(source, ".hidden")
        let sizable = child(source, "8MiB.bin")
        try write("initial", to: data)
        try write("hidden", to: hidden)
        try Data(repeating: 0xA4, count: 8 * 1024 * 1024).write(to: sizable)
        let stamp = Date(timeIntervalSince1970: 1_700_002_000)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: data.path)
        try fm.createSymbolicLink(atPath: child(source, "alias").path, withDestinationPath: "nested")
        try fm.createSymbolicLink(atPath: child(source, "dangling").path, withDestinationPath: "absent")

        let engine = CopyEngine(control: CopyControl())
        let targetRoot = child(target, source.lastPathComponent)
        let output = child(child(targetRoot, "nested"), data.lastPathComponent)
        func plan(_ mode: CopyMode, verify: Bool = false) throws -> CopyPlan {
            try engine.plan(sources: [source], destination: target, mode: mode, verify: verify)
        }
        var reports: [CopyProgress] = []
        let first = try plan(.difference, verify: true)
        try check(!fm.fileExists(atPath: targetRoot.path), "Scan wrote files")
        try check(first.folderCount == 3 && first.targetCount == 5, "Incorrect first plan")
        FileHandle.standardError.write(Data("Starting first\n".utf8))
        try engine.execute(first) { reports.append($0) }
        try check(try contents(output) == "initial", "Content mismatch")
        try check(try contents(child(targetRoot, ".hidden")) == "hidden", "Hidden file lost")
        try check(try fm.destinationOfSymbolicLink(atPath: child(targetRoot, "alias").path) == "nested", "Link followed")
        try check(try fm.destinationOfSymbolicLink(atPath: child(targetRoot, "dangling").path) == "absent", "Dangling link lost")
        try check(fm.fileExists(atPath: child(targetRoot, "empty").path), "Empty directory lost")
        try check(reports.contains { $0.phase.contains("SHA-256") }, "Verification skipped")
        try check(reports.last?.completed == 5, "Progress totals")
        try check(try plan(.difference).skipCount == 5, "Diff did not skip unchanged files")

        try write("changed", to: data)
        try fm.setAttributes([.modificationDate: stamp.addingTimeInterval(-60)], ofItemAtPath: data.path)
        try check(try plan(.missing).targetCount == 0, "Missing-only would overwrite")
        try check(try plan(.newer).targetCount == 0, "Newer selected older file")
        try check(try plan(.overwrite).targetCount == 5, "Overwrite missed existing files")
        try check(try plan(.difference).targetCount == 1, "Diff missed changed file")
        try fm.setAttributes([.modificationDate: stamp.addingTimeInterval(60)], ofItemAtPath: data.path)
        try check(try plan(.newer).targetCount == 1, "Newer missed newer timestamp")

        let extra = try folder("extra", in: targetRoot)
        try write("unrelated", to: child(extra, "contents"))
        let unrelated = child(target, "do-not-touch.txt")
        try write("outside", to: unrelated)
        let mirror = try plan(.mirror)
        try check(mirror.removals.map { $0.url.path } == [extra.path], "Mirror scope mismatch")
        FileHandle.standardError.write(Data("Starting mirror\n".utf8))
        try engine.execute(mirror, report: { _ in }, trash: { url in
            try fm.moveItem(at: url, to: child(recycled, url.lastPathComponent))
        })
        try check(try contents(output) == "changed", "Mirror did not update file")
        try check(!fm.fileExists(atPath: extra.path) && fm.fileExists(atPath: unrelated.path), "Mirror scope altered")
        try check(try contents(child(child(recycled, "extra"), "contents")) == "unrelated", "Mirror discarded content")

        let move = try plan(.move, verify: true)
        FileHandle.standardError.write(Data("Starting move\n".utf8))
        try engine.execute(move, report: { _ in }, trash: { url in
            try fm.moveItem(at: url, to: child(recycled, url.lastPathComponent))
        })
        try check(!fm.fileExists(atPath: source.path) && fm.fileExists(atPath: targetRoot.path), "Move did not finish")
        try check(try contents(output) == "changed", "Move target lost")

        let sample = child(root, "sample.txt")
        try write("source", to: sample)
        let sampleTarget = child(target, sample.lastPathComponent)
        try write("existing", to: sampleTarget)
        let token = CopyControl()
        let stoppingEngine = CopyEngine(control: token)
        let pending = try stoppingEngine.plan(sources: [sample], destination: target, mode: .overwrite, verify: true)
        do {
            try stoppingEngine.execute(pending) { _ in token.cancel() }
            throw AssertionFailure(text: "Cancellation failed")
        } catch is CancellationError {}
        try check(try contents(sampleTarget) == "existing", "Cancelled overwrite destroyed previous file")
        try check(try !fm.contentsOfDirectory(atPath: target.path).contains { $0.hasPrefix(".swiftcopy-") },
                  "Cancellation left staging directory")

        let pendingChange = try engine.plan(sources: [sample], destination: target, mode: .overwrite, verify: true)
        try write("external edit", to: sampleTarget)
        try expectFailure("Changed target was overwritten") { try engine.execute(pendingChange) { _ in } }
        try check(try contents(sampleTarget) == "external edit", "Changed destination overwritten")

        let directory = try folder("safety", in: root)
        let inside = try folder("inner", in: directory)
        try expectFailure("Nested target allowed") {
            _ = try engine.plan(sources: [directory], destination: inside, mode: .mirror, verify: false)
        }
        try expectFailure("Nested sources allowed") {
            _ = try engine.plan(sources: [directory, inside], destination: target, mode: .difference, verify: false)
        }
        let matchingName = try folder("safety", in: target)
        let contained = try folder("contained", in: matchingName)
        try expectFailure("A planned target contained a different source") {
            _ = try engine.plan(sources: [directory, contained], destination: target, mode: .difference, verify: false)
        }
        try fm.removeItem(at: matchingName)
        let prefix = try folder("safety-sibling", in: root)
        let distinct = try engine.plan(sources: [directory, prefix], destination: target, mode: .difference, verify: false)
        try check(distinct.folderCount == 3, "A shared pathname prefix was mistaken for an ancestor")
        let outsideDestination = try folder("outside", in: root)
        try fm.createSymbolicLink(atPath: child(target, "safety").path, withDestinationPath: outsideDestination.path)
        try expectFailure("Destination symlink followed") {
            _ = try engine.plan(sources: [directory], destination: target, mode: .mirror, verify: false)
        }
        print("PASS: scan, SHA-256, difference, missing only, newer only, overwrite, mirror, move, symlinks, empty folders, stale target, cancellation and overlapping paths")
    }
}
