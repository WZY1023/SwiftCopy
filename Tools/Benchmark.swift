import CryptoKit
import Foundation

struct Trial {
    let mode: TransferMode
    let buffer: TransferBuffer
    let cache: Bool
    let clone: Bool

    var key: String {
        [mode.rawValue, String(buffer.rawValue), cache ? "cached" : "nocache", clone ? "clone" : "data"].joined(separator: "/")
    }
}

@main
struct Benchmark {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4 else { exit(2) }
        let scenario = args[1]
        let fm = FileManager.default
        let source = URL(fileURLWithPath: args[2]).standardizedFileURL
        let destination = URL(fileURLWithPath: args[3]).standardizedFileURL

        func describe(_ profile: DiskProfile?) -> String {
            guard let profile else { return "unknown" }
            return "\(profile.wholeDisks.sorted())/ssd=\(profile.solidState.map(String.init) ?? "?")/virtual=\(profile.isVirtual)"
        }
        let lookup = DiskLookup()
        print("TOPOLOGY \(scenario) \(describe(lookup.profile(for: source))) -> \(describe(lookup.profile(for: destination)))")

        func contents(_ root: URL) throws -> [String: SHA256.Digest] {
            func hash(_ url: URL) throws -> SHA256.Digest {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var hash = SHA256()
                while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
                    hash.update(data: data)
                }
                return hash.finalize()
            }
            var result: [String: SHA256.Digest] = [:]
            if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let file as URL in enumerator {
                    if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                        result[String(file.path.dropFirst(root.path.count))] = try hash(file)
                    }
                }
            }
            return result
        }

        let trials: [Trial]
        if scenario == "small" {
            trials = [
                Trial(mode: .native, buffer: .medium, cache: true, clone: false),
                Trial(mode: .automatic, buffer: .medium, cache: true, clone: true),
                Trial(mode: .parallel, buffer: .medium, cache: true, clone: false),
            ]
        } else {
            var options = [
                Trial(mode: .native, buffer: .medium, cache: true, clone: false),
                Trial(mode: .batched, buffer: .small, cache: false, clone: false),
                Trial(mode: .batched, buffer: .medium, cache: false, clone: false),
                Trial(mode: .parallel, buffer: .medium, cache: false, clone: false),
                Trial(mode: .automatic, buffer: .medium, cache: false, clone: false),
            ]
            if scenario == "ssd" {
                options.append(Trial(mode: .parallel, buffer: .medium, cache: true, clone: false))
                options.append(Trial(mode: .automatic, buffer: .medium, cache: true, clone: true))
            }
            trials = options
        }

        let expected = try contents(source)
        guard !expected.isEmpty else { throw CopyIssue("No fixtures") }
        for round in 0..<3 {
            for index in trials.indices {
                let trial = trials[(index + round) % trials.count]
                let unique = destination.appendingPathComponent("trial-" + UUID().uuidString)
                try fm.createDirectory(at: unique, withIntermediateDirectories: false)
                defer { try? fm.removeItem(at: unique) }
                let engine = CopyEngine(control: CopyControl())
                let plan = try engine.plan(sources: [source], destination: unique, mode: .overwrite, verify: false)
                let settings = TransferSettings(mode: trial.mode, buffer: trial.buffer, noCache: !trial.cache, clone: trial.clone)
                var paths = Set<String>()
                let start = DispatchTime.now().uptimeNanoseconds
                try engine.execute(plan, transfer: settings, report: { paths.insert($0.phase) })
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                let actual = try contents(unique.appendingPathComponent(source.lastPathComponent))
                guard actual == expected && expected.count == plan.targetCount else { throw CopyIssue("SHA mismatch \(trial.key)") }
                let stats = [scenario, trial.key, String(round + 1), String(plan.targetCount), String(plan.byteCount),
                             String(format: "%.6f", elapsed), paths.sorted().joined(separator: "+")]
                print("RESULT " + stats.joined(separator: "\t"))
                fflush(stdout)
            }
        }
    }
}
