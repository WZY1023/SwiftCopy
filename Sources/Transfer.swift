import Darwin
import Foundation

enum TransferMode: String, CaseIterable, Identifiable {
    case automatic, batched, parallel, native
    var id: Self { self }
    var title: String {
        switch self {
        case .automatic: return "自动"
        case .batched: return "分批读写"
        case .parallel: return "并行读写"
        case .native: return "系统复制"
        }
    }
}

enum TransferBuffer: Int, CaseIterable, Identifiable {
    case small = 16, medium = 64, large = 128, extraLarge = 256
    var id: Self { self }
    var bytes: Int { rawValue * 1024 * 1024 }
}

enum VerificationMode: String, CaseIterable, Identifiable {
    case automatic, perFile, batched
    var id: Self { self }
    var title: String {
        switch self {
        case .automatic: return "自动"
        case .perFile: return "逐文件"
        case .batched: return "分批"
        }
    }

    static let maximumBatchBytes: Int64 = 256 * 1024 * 1024
    static let maximumBatchFiles = 64

    func resolve(source: DiskProfile?, destination: DiskProfile?) -> Self {
        guard self == .automatic else { return self }
        guard let source, let destination,
              !source.isVirtual, !destination.isVirtual,
              source.solidState == false, destination.solidState == false,
              !source.wholeDisks.isDisjoint(with: destination.wholeDisks) else { return .perFile }
        return .batched
    }
}

struct TransferSettings {
    var mode: TransferMode = .automatic
    var buffer: TransferBuffer = .medium
    var noCache = false
    var clone = true
    var verification = VerificationMode.automatic
}

struct DiskProfile: Equatable {
    let wholeDisks: Set<String>
    let solidState: Bool?
    let isVirtual: Bool
}

struct DiskLookup {
    private let info: (String) -> [String: Any]?

    init(info: @escaping (String) -> [String: Any]? = Self.diskInfo) {
        self.info = info
    }

    func profile(for url: URL) -> DiskProfile? {
        var info = statfs()
        guard url.withUnsafeFileSystemRepresentation({ statfs($0!, &info) }) == 0 else { return nil }
        let mountSource = withUnsafeBytes(of: info.f_mntfromname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard mountSource.hasPrefix("/dev/disk") else { return nil }
        return profile(forDevice: String(mountSource.dropFirst(5)))
    }

    func profile(forDevice device: String) -> DiskProfile? {
        guard let volume = info(device) else { return nil }
        let stores = (volume["APFSPhysicalStores"] as? [[String: Any]] ?? [])
            .compactMap { $0["APFSPhysicalStore"] as? String }
        var identifiers = Set<String>()
        var solid: [Bool?] = []
        var isVirtual = volume["VirtualOrPhysical"] as? String == "Virtual"
        for partition in stores.isEmpty ? [device] : stores {
            // Disk identifiers use a numbered whole disk followed by zero or more slice suffixes.
            guard partition.range(of: #"^disk[0-9]+(?:s[0-9]+)*$"#, options: .regularExpression) != nil else {
                return nil
            }
            let identifier = String(partition.dropFirst(4).prefix(while: \.isNumber))
            let whole = "disk" + identifier
            guard identifiers.insert(whole).inserted else { continue }
            let details = whole == device ? volume : info(whole)
            isVirtual = isVirtual || details?["VirtualOrPhysical"] as? String == "Virtual"
                || details?["BusProtocol"] as? String == "Disk Image"
            let medium = details?["SolidState"] as? Bool
            solid.append(medium ?? (stores.count <= 1 ? volume["SolidState"] as? Bool : nil))
        }
        let medium: Bool? = solid.contains(false) ? false : solid.allSatisfy { $0 == true } ? true : nil
        return DiskProfile(wholeDisks: identifiers, solidState: medium, isVirtual: isVirtual)
    }

    static func choose(source: DiskProfile?, destination: DiskProfile?, sameVolume: Bool) -> TransferMode {
        if let source, let destination {
            let shared = !source.wholeDisks.isDisjoint(with: destination.wholeDisks)
            if shared { return !source.isVirtual && !destination.isVirtual &&
                source.solidState == true && destination.solidState == true ? .parallel : .batched }
            // Separate virtual devices can still be backed by the same physical disk.
            if source.isVirtual || destination.isVirtual { return .native }
            return .parallel
        }
        return sameVolume ? .batched : .native
    }

    static func diskInfo(_ device: String) -> [String: Any]? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", device]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any]
        } catch {
            return nil
        }
    }
}

private final class ReadWriteQueue {
    private let condition = NSCondition()
    private var count = 0
    private var error: Error?
    let capacity: Int

    init(capacity: Int) { self.capacity = capacity }

    func awaitSlot(forReading: Bool) throws {
        condition.lock()
        defer { condition.unlock() }
        while error == nil && (forReading ? count == capacity : count == 0) {
            condition.wait()
        }
        if let error { throw error }
    }

    func advance(by delta: Int) {
        condition.lock()
        count += delta
        condition.broadcast()
        condition.unlock()
    }

    func fail(_ issue: Error) {
        condition.lock()
        if error == nil { error = issue }
        condition.broadcast()
        condition.unlock()
    }
}

struct BufferedTransfer {
    let control: CopyControl
    let settings: TransferSettings
    let mode: TransferMode
    // One reusable memory region per job. Both workers share it in parallel mode.
    let buffer: UnsafeMutableRawPointer

    private static let chunk = 2 * 1024 * 1024

    func copy(_ entry: CopyEntry, original: FileStamp, to staged: URL, bytes: @escaping (Int64) -> Void) throws {
        let source = entry.source
        let sourceFD = source.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard sourceFD >= 0 else { throw CopyIssue.posix("无法打开源文件", source) }
        defer { close(sourceFD) }
        var sourceStat = stat()
        guard fstat(sourceFD, &sourceStat) == 0 else { throw CopyIssue.posix("无法读取文件信息", source) }
        guard FileStamp(sourceStat).sameFileVersion(as: original) else {
            throw CopyIssue("开始读取前源文件发生变化 · \(source.path)")
        }

        let targetFD = staged.withUnsafeFileSystemRepresentation {
            open($0!, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard targetFD >= 0 else { throw CopyIssue.posix("无法创建临时文件", staged) }
        var targetOpen = true
        defer { if targetOpen { close(targetFD) } }
        if settings.noCache {
            // Not all filesystems honor F_NOCACHE. The transfer remains valid if they ignore it.
            _ = fcntl(sourceFD, F_NOCACHE, 1)
            _ = fcntl(targetFD, F_NOCACHE, 1)
        }

        let size = sourceStat.st_size
        if mode == .batched {
            var transferred: Int64 = 0
            while transferred < size {
                let batch = Int(min(size - transferred, Int64(settings.buffer.bytes)))
                var offset = 0
                while offset < batch {
                    let amount = min(Self.chunk, batch - offset)
                    try readChunk(sourceFD, into: buffer + offset, amount: amount, url: source)
                    offset += amount
                }
                offset = 0
                while offset < batch {
                    let amount = min(Self.chunk, batch - offset)
                    try writeChunk(targetFD, from: buffer + offset, amount: amount, url: entry.target)
                    offset += amount
                    bytes(transferred + Int64(offset))
                }
                transferred += Int64(batch)
            }
        } else {
            let slotCount = settings.buffer.bytes / Self.chunk
            let queue = ReadWriteQueue(capacity: slotCount)
            let reader = DispatchGroup()
            let address = UInt(bitPattern: buffer)
            DispatchQueue.global(qos: .userInitiated).async(group: reader) {
                do {
                    let region = UnsafeMutableRawPointer(bitPattern: address)!
                    var offset: Int64 = 0
                    var slot = 0
                    while offset < size {
                        let amount = Int(min(size - offset, Int64(Self.chunk)))
                        try queue.awaitSlot(forReading: true)
                        try readChunk(sourceFD, into: region + slot * Self.chunk, amount: amount, url: source)
                        queue.advance(by: 1)
                        slot = (slot + 1) % slotCount
                        offset += Int64(amount)
                    }
                } catch {
                    queue.fail(error)
                }
            }
            defer { reader.wait() }
            do {
                var transferred: Int64 = 0
                var slot = 0
                while transferred < size {
                    let amount = Int(min(size - transferred, Int64(Self.chunk)))
                    try queue.awaitSlot(forReading: false)
                    try writeChunk(targetFD, from: buffer + slot * Self.chunk, amount: amount, url: entry.target)
                    queue.advance(by: -1)
                    slot = (slot + 1) % slotCount
                    transferred += Int64(amount)
                    bytes(transferred)
                }
            } catch {
                queue.fail(error)
                throw error
            }
        }

        try control.check()
        guard fcopyfile(sourceFD, targetFD, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw CopyIssue.posix("无法复制文件元数据", entry.target)
        }
        targetOpen = false
        guard close(targetFD) == 0 else { throw CopyIssue.posix("无法关闭写入文件", entry.target) }
    }

    private func readChunk(_ fd: Int32, into memory: UnsafeMutableRawPointer, amount: Int, url: URL) throws {
        var offset = 0
        while offset < amount {
            try control.check()
            let result = read(fd, memory + offset, amount - offset)
            if result < 0 && errno == EINTR { continue }
            if result < 0 { throw CopyIssue.posix("读取失败", url) }
            guard result > 0 else { throw CopyIssue("源文件在复制期间变短 · \(url.path)") }
            offset += result
        }
    }

    private func writeChunk(_ fd: Int32, from memory: UnsafeRawPointer, amount: Int, url: URL) throws {
        var offset = 0
        while offset < amount {
            try control.check()
            let result = write(fd, memory + offset, amount - offset)
            if result < 0 && errno == EINTR { continue }
            if result <= 0 { throw CopyIssue.posix("写入失败", url, code: result < 0 ? errno : EIO) }
            offset += result
        }
    }
}
