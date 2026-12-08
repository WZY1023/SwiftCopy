import CryptoKit
import Darwin
import Foundation

enum CheckFailure: Error { case unexpectedSuccess }

@main
struct TransferChecks {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func require(_ predicate: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try predicate() else { throw CopyIssue(message) }
        }

        let source = root.appendingPathComponent("data")
        let destination = root.appendingPathComponent("output")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let output = destination.appendingPathComponent("data")
        let random = (0..<(3 * 1024 * 1024 + 11)).map { UInt8(truncatingIfNeeded: ($0 / 53) ^ ($0 % 227)) }
        _ = fm.createFile(atPath: source.path, contents: nil)
        let writer = try FileHandle(forWritingTo: source)
        let block = Data(random)
        for _ in 0..<14 { try writer.write(contentsOf: block) }
        try writer.close()
        try fm.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_700_000_123)],
                             ofItemAtPath: source.path)
        let attr = "org.swiftcopy.test"
        try require(setxattr(source.path, attr, "yes", 3, 0, 0) == 0, "setxattr failed")
        let expected = SHA256.hash(data: try Data(contentsOf: source, options: .mappedIfSafe))
        let parents: [String: [String: Any]] = [
            "disk4s2": ["SolidState": false], "disk4s3": ["SolidState": false],
            "disk4": ["SolidState": false],
            "disk6s1": ["APFSPhysicalStores": [["APFSPhysicalStore": "disk8s1"]]],
            "disk7s1": ["APFSPhysicalStores": [["APFSPhysicalStore": "disk8s2"]]],
            "disk8": ["SolidState": true],
            "disk9s2": ["SolidState": false], "disk9": ["SolidState": false],
        ]
        let lookup = DiskLookup(info: { parents[$0] })
        func choose(_ source: String, _ target: String) -> TransferMode {
            DiskLookup.choose(source: lookup.profile(forDevice: source), destination: lookup.profile(forDevice: target),
                              sameVolume: source == target)
        }
        try require(choose("disk4s2", "disk4s3") == .batched, "HDD slices were treated as different drives")
        try require(choose("disk6s1", "disk7s1") == .parallel, "SSD APFS stores not resolved")
        try require(lookup.profile(forDevice: "disk6s1")?.wholeDisks == ["disk8"], "APFS mapped to synthesized device")
        try require(choose("disk4s3", "disk9s2") == .parallel, "Separate HDDs were not pipelined")
        try require(choose("unmapped1", "unmapped2") == .native, "Unknown topology did not fall back")

        func verificationMode(_ source: String, _ target: String) -> VerificationMode {
            VerificationMode.automatic.resolve(source: lookup.profile(forDevice: source),
                                                destination: lookup.profile(forDevice: target))
        }
        try require(verificationMode("disk4s2", "disk4s3") == .batched, "Shared HDD did not batch verification")
        try require(verificationMode("disk6s1", "disk7s1") == .perFile, "SSD verification was batched automatically")
        try require(verificationMode("disk4s3", "disk9s2") == .perFile, "Independent HDD verification was batched automatically")
        try require(verificationMode("unmapped1", "unmapped2") == .perFile, "Unknown verification policy did not fall back")

        for mode in [TransferMode.batched, .parallel] {
            let token = CopyControl()
            let engine = CopyEngine(control: token)
            let params = TransferSettings(mode: mode, buffer: .small, noCache: true, clone: false)
            let plan = try engine.plan(sources: [source], destination: destination, mode: .overwrite, verify: true)
            var progress: [CopyProgress] = []
            try engine.execute(plan, transfer: params, report: { progress.append($0) })
            try require(progress.contains { $0.phase.contains(mode.title) && $0.bytes > 0 && $0.bytes < plan.byteCount },
                        "Buffered mode or progress not exercised")
            try require(zip(progress, progress.dropFirst()).allSatisfy { $0.bytes <= $1.bytes }, "Progress went backwards")
            try require(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected, "Copied data differs")
            try require(getxattr(output.path, attr, nil, 0, 0, 0) == 3, "Extended attribute lost")
            try require(try fm.attributesOfItem(atPath: output.path)[.posixPermissions] as? Int == 0o640, "Permissions lost")
            try require(try engine.plan(sources: [source], destination: destination, mode: .difference, verify: false)
                .skipCount == 1, "Modification time was lost")
            let pending = try engine.plan(sources: [source], destination: destination, mode: .overwrite, verify: false)
            do {
                try engine.execute(pending, transfer: params, report: { event in
                    if event.bytes >= 4 * 1024 * 1024 { token.cancel() }
                })
                throw CopyIssue("Cancel returned success")
            } catch is CancellationError {}
            try require(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected, "Cancellation replaced target")
            try require(try fm.contentsOfDirectory(atPath: destination.path) == ["data"], "Cancelled staging data remains")
            print("PASS \(mode.rawValue): hash, queue wrap, tail, xattr, permissions, mtime, monotonic progress, mid-copy cancellation")
        }

        let stableEngine = CopyEngine(control: CopyControl())
        let metadataOnly = try stableEngine.plan(sources: [source], destination: destination, mode: .overwrite, verify: false)
        var changedCTime = false
        try stableEngine.execute(metadataOnly, transfer: TransferSettings(mode: .parallel, buffer: .small, clone: false)) { event in
            if !changedCTime && event.bytes >= 2 * 1024 * 1024 {
                changedCTime = setxattr(source.path, "org.swiftcopy.ephemeral", "x", 1, 0, 0) == 0
                _ = removexattr(source.path, "org.swiftcopy.ephemeral", 0)
            }
        }
        try require(changedCTime, "Failed to trigger a ctime-only change")
        try require(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected,
                    "A ctime-only change corrupted the copied data")
        print("PASS ctime-only change is checked by hash before publishing")
        let interrupted = try stableEngine.plan(sources: [source], destination: destination, mode: .overwrite, verify: false)
        let truncation = try FileHandle(forWritingTo: source)
        defer { try? truncation.close() }
        var changed = false
        do {
            try stableEngine.execute(interrupted, transfer: TransferSettings(mode: .parallel, buffer: .small, clone: false)) { event in
                if !changed && event.bytes >= 2 * 1024 * 1024 {
                    changed = true
                    truncation.truncateFile(atOffset: 0)
                }
            }
            throw CheckFailure.unexpectedSuccess
        } catch is CopyIssue {}
        try require(changed, "Reader failure was not triggered")
        try require(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected,
                    "A read failure replaced the old destination")
        try require(try fm.contentsOfDirectory(atPath: destination.path) == ["data"],
                    "A read failure left a staging directory")
        print("PASS changed source aborts both workers and preserves target")

        let sparse = root.appendingPathComponent("sparse")
        _ = fm.createFile(atPath: sparse.path, contents: Data([1]))
        let sparseWriter = try FileHandle(forWritingTo: sparse)
        try sparseWriter.seek(toOffset: 32 * 1024 * 1024 - 1)
        try sparseWriter.write(contentsOf: Data([2]))
        try sparseWriter.close()
        let engine = CopyEngine(control: CopyControl())
        let sparsePlan = try engine.plan(sources: [sparse], destination: destination, mode: .overwrite, verify: true)
        try engine.execute(sparsePlan, transfer: TransferSettings(mode: .parallel, clone: false), report: { _ in })
        let outputStamp = try FileStamp.read(destination.appendingPathComponent("sparse"))
        try require(outputStamp?.needsNativeDataCopy == true, "Sparse destination was fully allocated")
        print("PASS sparse and disk topology")
        try verifyBatches(in: root)

    }

    private static func verifyBatches(in root: URL) throws {
        let fm = FileManager.default
        let input = root.appendingPathComponent("batch-input")
        let output = root.appendingPathComponent("batch-output")
        try fm.createDirectory(at: input, withIntermediateDirectories: false)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)

        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw CopyIssue(message) }
        }
        let settings = TransferSettings(mode: .native, clone: false, verification: .batched)
        let count = VerificationMode.maximumBatchFiles
        let files = try (0...count).map { index -> URL in
            let name = String(format: "item-%03d", index)
            let source = input.appendingPathComponent(name)
            try Data("new-\(index)".utf8).write(to: source)
            try Data("old".utf8).write(to: output.appendingPathComponent(name))
            return source
        }

        let engine = CopyEngine(control: CopyControl())
        let batch = try engine.plan(sources: files, destination: output, mode: .overwrite, verify: true)
        var events: [CopyProgress] = []
        try engine.execute(batch, transfer: settings, report: { events.append($0) })
        let reads = events.filter { $0.phase.contains("校验 SHA-256 ·") }
        try require(reads.count == 2 * (count + 1), "Unexpected number of verification phases")
        try require(reads.prefix(count).allSatisfy { $0.phase.hasSuffix("源文件") },
                    "Sources were not read together")
        try require(reads.dropFirst(count).prefix(count).allSatisfy { $0.phase.hasSuffix("目标文件") },
                    "Targets were not read together")
        try require(reads[2 * count].completed == count && reads.last?.completed == count,
                    "The batch size limit or final partial batch failed")
        try require(events.last?.completed == count + 1, "Batch did not publish every file")
        try require(events.first(where: { $0.phase.hasSuffix("目标文件") })?.verifiedBytes == 0
                    && events.last?.verifiedBytes == batch.byteCount
                    && zip(events, events.dropFirst()).allSatisfy { $0.verifiedBytes <= $1.verifiedBytes },
                    "Verification progress did not follow published bytes")
        for (index, source) in files.enumerated() {
            let result = try String(contentsOf: output.appendingPathComponent(source.lastPathComponent), encoding: .utf8)
            try require(result == "new-\(index)", "Batch published incorrect contents")
        }

        for cancel in [false, true] {
            let token = CopyControl()
            let engine = CopyEngine(control: token)
            let pair = Array(files.prefix(2))
            let originals = pair.map { output.appendingPathComponent($0.lastPathComponent) }
            for original in originals { try Data("preserve".utf8).write(to: original) }
            let plan = try engine.plan(sources: pair, destination: output, mode: .move, verify: true)
            var injected = false
            var moved = false
            do {
                try engine.execute(plan, transfer: settings, report: { event in
                    guard event.phase.hasSuffix("目标文件"), event.path == originals[1].path, !injected else { return }
                    if cancel {
                        injected = true
                        token.cancel()
                    } else {
                        let staged = try? fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                            .filter { $0.lastPathComponent.hasPrefix(".swiftcopy-") }
                            .map { $0.appendingPathComponent("payload") }
                        guard let corrupt = staged?.first(where: { (try? Data(contentsOf: $0)) == Data("new-1".utf8) }),
                              (try? Data("broken".utf8).write(to: corrupt)) != nil else { return }
                        injected = true
                    }
                }, trash: { _ in moved = true })
                throw CheckFailure.unexpectedSuccess
            } catch is CancellationError {
                try require(cancel, "Wrong outcome for corruption")
            } catch is CopyIssue {
                try require(!cancel, "Wrong outcome for cancellation")
            }
            try require(injected && !moved, "Failure injection did not protect the move sources")
            for original in originals {
                let result = try String(contentsOf: original, encoding: .utf8)
                try require(result == "preserve", "An unverified batch replaced a target")
            }
            let names = try fm.contentsOfDirectory(atPath: output.path)
            try require(!names.contains { $0.hasPrefix(".swiftcopy-") }, "Staging directories were left behind")
        }
        let limit = VerificationMode.maximumBatchBytes
        let largeSizes = [limit / 2 + 1, limit / 2 + 1, limit + 1]
        let sparseSources = try largeSizes.enumerated().map { index, size -> URL in
            let file = input.appendingPathComponent("sparse-\(index)")
            try Data([UInt8(index)]).write(to: file)
            let writer = try FileHandle(forWritingTo: file)
            defer { try? writer.close() }
            try writer.truncate(atOffset: UInt64(size))
            return file
        }
        let largePlan = try engine.plan(sources: sparseSources, destination: output, mode: .overwrite, verify: true)
        var batchStarts: [Int64] = []
        try engine.execute(largePlan, transfer: settings, report: { event in
            if event.phase.hasSuffix("源文件") { batchStarts.append(event.bytes) }
        })
        var sum: Int64 = 0
        let expectedStarts = largeSizes.map { size in sum += size; return sum }
        try require(batchStarts == expectedStarts, "The byte limit or individual oversized file was handled incorrectly")
        print("PASS batched verification ordering, file and byte limits, oversized file, partial batch, cancellation, corruption and move safety")
    }

}
