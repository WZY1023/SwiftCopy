import CryptoKit
import Darwin
import Foundation

enum CopyMode: String, CaseIterable, Identifiable {
    case difference, missing, newer, overwrite, mirror, move
    var id: Self { self }
    var title: String {
        switch self {
        case .difference: return "差异复制"
        case .missing: return "仅复制缺失项"
        case .newer: return "仅复制更新项"
        case .overwrite: return "全部覆盖"
        case .mirror: return "镜像同步"
        case .move: return "移动"
        }
    }
    var detail: String {
        switch self {
        case .difference: return "文件大小或修改时间不同时复制。"
        case .missing: return "保留目标中已有的同名项。"
        case .newer: return "复制缺失项，以及源文件修改时间较新的项目。"
        case .overwrite: return "复制全部文件，覆盖同名文件。"
        case .mirror: return "差异复制，并将对应目标文件夹内的多余项移到废纸篓。"
        case .move: return "复制全部文件，成功后将所选源项目移到废纸篓。"
        }
    }
    var usesTrash: Bool { self == .mirror || self == .move }
}

struct CopyIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static func posix(_ operation: String, _ url: URL, code: Int32 = errno) -> Self {
        Self("\(operation) · \(url.path)\n\(String(cString: strerror(code)))")
    }
}

final class CopyControl {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

struct FileStamp: Equatable {
    enum Kind { case directory, file, link, other }
    let kind: Kind
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let allocatedBlocks: Int64
    let flags: UInt32
    let permissions: mode_t
    let owner: uid_t
    let group: gid_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    static func read(_ url: URL) throws -> Self? {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw CopyIssue.posix("无法读取文件信息", url, code: code)
        }
        return Self(info)
    }

    init(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .link
        default: kind = .other
        }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        allocatedBlocks = info.st_blocks
        flags = info.st_flags
        permissions = info.st_mode
        owner = info.st_uid
        group = info.st_gid
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }

    // Allocation can change after a filesystem flush without changing the file.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sameFileVersion(as: rhs) && lhs.flags == rhs.flags
            && lhs.changedSeconds == rhs.changedSeconds && lhs.changedNanos == rhs.changedNanos
    }

    func sameFileVersion(as other: Self) -> Bool {
        // macOS may set the document-tracking flag without changing contents or permissions.
        sameObject(as: other) && size == other.size && (flags ^ other.flags) & ~UInt32(UF_TRACKED) == 0
            && permissions == other.permissions && owner == other.owner && group == other.group
            && modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos
    }

    var needsNativeDataCopy: Bool {
        flags & UInt32(UF_COMPRESSED) != 0 || allocatedBlocks < (size / 512)
    }

    func sameObject(as other: Self?) -> Bool {
        guard let other else { return false }
        return kind == other.kind && device == other.device && inode == other.inode
    }

    var modification: Double {
        Double(modifiedSeconds) + Double(modifiedNanos) / 1_000_000_000
    }
}

enum CopyAction: String { case folder = "创建文件夹", copy = "复制", replace = "覆盖", skip = "跳过", trash = "移到废纸篓" }

struct CopyEntry: Equatable {
    let source: URL
    let target: URL
    let original: FileStamp
    let existing: FileStamp?
    let action: CopyAction

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.target == rhs.target && lhs.action == rhs.action
            && lhs.existing == rhs.existing
            && (lhs.original.kind == .file ? lhs.original.sameFileVersion(as: rhs.original) : lhs.original == rhs.original)
    }
}

struct TrashEntry: Equatable {
    let url: URL
    let snapshot: [URL: FileStamp]
}

struct CopyPlan: Equatable {
    let destination: URL
    let destinationStamp: FileStamp
    let entries: [CopyEntry]
    let removals: [TrashEntry]
    let moveSources: [URL]
    let verify: Bool
    let targetCount: Int
    let skipCount: Int
    let folderCount: Int
    let byteCount: Int64
}

struct CopyProgress {
    let phase: String
    let path: String
    let bytes: Int64
    let completed: Int
    var verifiedBytes: Int64 = 0
}

private struct StagedCopy {
    let entry: CopyEntry
    let directory: URL
    let payload: URL
    let sourceStamp: FileStamp
    let payloadStamp: FileStamp
    let transferPhase: String
}

private final class NativeProgress {
    let control: CopyControl
    let update: (Int64) -> Void

    init(control: CopyControl, update: @escaping (Int64) -> Void) {
        self.control = control
        self.update = update
    }

    static let callback: copyfile_callback_t = { what, stage, state, _, _, context in
        guard let context else { return COPYFILE_CONTINUE }
        let progress = Unmanaged<NativeProgress>.fromOpaque(context).takeUnretainedValue()
        if progress.control.isCancelled { return COPYFILE_QUIT }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var bytes: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &bytes) == 0 {
                progress.update(bytes)
            }
        }
        return COPYFILE_CONTINUE
    }
}

struct CopyEngine {
    private let fm = FileManager.default
    let control: CopyControl

    private func normalizedSource(_ raw: URL) -> URL {
        let url = raw.standardizedFileURL
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return parent.appendingPathComponent(url.lastPathComponent, isDirectory: false).standardizedFileURL
    }

    private func children(_ url: URL) throws -> [URL] {
        try fm.contentsOfDirectory(atPath: url.path).sorted().map {
            url.appendingPathComponent($0, isDirectory: false)
        }
    }

    private func stamp(_ url: URL) throws -> FileStamp {
        guard let value = try FileStamp.read(url) else { throw CopyIssue("项目已不存在 · \(url.path)") }
        return value
    }

    private func pathKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }

    private func contains(_ outer: URL, _ inner: URL) -> Bool {
        let parent = pathKey(outer.path)
        let child = pathKey(inner.path)
        return child == parent || child.hasPrefix(parent == "/" ? "/" : parent + "/")
    }

    private func ancestorPaths(of path: String) -> [String] {
        var parents: [String] = []
        var end = path.endIndex
        while let slash = path[..<end].lastIndex(of: "/") {
            if slash == path.startIndex {
                if path != "/" { parents.append("/") }
                break
            }
            parents.append(String(path[..<slash]))
            end = slash
        }
        return parents
    }

    private func timestampTolerance(_ url: URL) -> Double {
        var info = statfs()
        guard url.withUnsafeFileSystemRepresentation({ statfs($0!, &info) }) == 0 else { return 0.000_001 }
        let filesystem = withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        switch filesystem {
        case "msdos": return 1.999_999
        case "exfat": return 0.009_999
        default: return 0.000_001
        }
    }

    private func tree(_ root: URL) throws -> [URL: FileStamp] {
        let initial = try stamp(root)
        var result: [URL: FileStamp] = [:]
        func walk(_ url: URL, _ entry: FileStamp) throws {
            try control.check()
            guard entry.device == initial.device else { throw CopyIssue("项目包含其他挂载的磁盘 · \(url.path)") }
            result[url] = entry
            if entry.kind == .directory {
                for child in try children(url) { try walk(child, stamp(child)) }
                guard try stamp(url) == entry else { throw CopyIssue("扫描期间文件夹发生变化 · \(url.path)") }
            }
        }
        try walk(root, initial)
        return result
    }

    func plan(sources: [URL], destination rawDestination: URL, mode: CopyMode, verify: Bool) throws -> CopyPlan {
        guard !sources.isEmpty else { throw CopyIssue("请选择源文件或文件夹。") }
        let destination = rawDestination.standardizedFileURL.resolvingSymlinksInPath()
        let destinationStamp = try stamp(destination)
        guard destinationStamp.kind == .directory else { throw CopyIssue("请选一个已存在的目标文件夹。") }

        let sources = sources.map(normalizedSource)
        let caseSensitive = try destination.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == true
        func destinationKey(_ name: String) -> String {
            caseSensitive ? name : pathKey(name)
        }
        let sourceParents = Set(sources.map { $0.deletingLastPathComponent() })
        let tolerance = max(timestampTolerance(destination), sourceParents.map(timestampTolerance).max() ?? 0)
        var rootNames = Set<String>()
        var sourcePaths = Set<String>()
        var sourceAncestors = Set<String>()
        for source in sources {
            try control.check()
            let key = pathKey(source.path)
            guard key != "/", rootNames.insert(destinationKey(source.lastPathComponent)).inserted else {
                throw CopyIssue("请选择名称各异的源项目，且源项目不能是根目录。")
            }
            guard sourcePaths.insert(key).inserted else {
                throw CopyIssue("源项目互相包含 · \(source.path)")
            }
            sourceAncestors.formUnion(ancestorPaths(of: key))
        }

        let destinationPath = pathKey(destination.path)
        let destinationInsideSource = sourcePaths.contains(destinationPath)
            || ancestorPaths(of: destinationPath).contains(where: sourcePaths.contains)
        for source in sources {
            try control.check()
            let target = destination.appendingPathComponent(source.lastPathComponent, isDirectory: false)
            let targetPath = pathKey(target.path)
            guard !destinationInsideSource, !sourcePaths.contains(targetPath), !sourceAncestors.contains(targetPath) else {
                throw CopyIssue("源和目标不能相同或互相包含 · \(target.path)")
            }
            guard !sourceAncestors.contains(pathKey(source.path)) else {
                throw CopyIssue("源项目互相包含 · \(source.path)")
            }
        }

        var entries: [CopyEntry] = []
        var removals: [TrashEntry] = []
        var targetCount = 0
        var skipCount = 0
        var folderCount = 0
        var byteCount: Int64 = 0

        func walk(_ source: URL, _ target: URL, _ targetParentExists: Bool, _ sourceDevice: dev_t) throws {
            try control.check()
            let original = try stamp(source)
            if mode == .move && original.device != sourceDevice {
                throw CopyIssue("源文件夹包含挂载的磁盘 · \(source.path)")
            }
            let existing = targetParentExists ? try FileStamp.read(target) : nil
            guard original.kind != .other else { throw CopyIssue("无法复制此类型的项目 · \(source.path)") }
            if original.sameObject(as: existing) { throw CopyIssue("源和目标指向同一个项目 · \(source.path)") }
            if let existing, existing.device != destinationStamp.device {
                throw CopyIssue("目标路径进入了其他挂载的磁盘 · \(target.path)")
            }

            if original.kind == .directory {
                guard existing == nil || existing?.kind == .directory else {
                    throw CopyIssue("同名文件和文件夹冲突 · \(target.path)")
                }
                entries.append(CopyEntry(source: source, target: target, original: original,
                                         existing: existing, action: .folder))
                if existing == nil { folderCount += 1 }
                let sourceChildren = try children(source)
                let names = Set(sourceChildren.map { destinationKey($0.lastPathComponent) })
                if names.count != sourceChildren.count {
                    throw CopyIssue("源中有名称会在目标磁盘上冲突的项目 · \(source.path)")
                }
                for child in sourceChildren {
                    let childTarget = target.appendingPathComponent(child.lastPathComponent, isDirectory: false)
                    try walk(child, childTarget, existing != nil, sourceDevice)
                }
                if mode == .mirror && existing != nil {
                    for child in try children(target) where !names.contains(destinationKey(child.lastPathComponent)) {
                        let snapshot = try tree(child)
                        guard snapshot[child]?.device == destinationStamp.device else {
                            throw CopyIssue("多余项是其他磁盘的挂载点 · \(child.path)")
                        }
                        removals.append(TrashEntry(url: child, snapshot: snapshot))
                    }
                }
                guard try stamp(source) == original else { throw CopyIssue("扫描期间源文件夹发生变化 · \(source.path)") }
                if let existing, try stamp(target) != existing {
                    throw CopyIssue("扫描期间目标文件夹发生变化 · \(target.path)")
                }
                return
            }

            var action: CopyAction = existing == nil ? .copy : .replace
            if let existing {
                if mode == .missing {
                    action = .skip
                } else {
                    guard existing.kind != .directory else {
                        throw CopyIssue("同名文件和文件夹冲突 · \(target.path)")
                    }
                    if original.kind == existing.kind {
                        let difference = original.modification - existing.modification
                        switch mode {
                        case .newer:
                            if difference <= tolerance { action = .skip }
                        case .difference, .mirror:
                            if original.kind == .link {
                                if try fm.destinationOfSymbolicLink(atPath: source.path)
                                    == fm.destinationOfSymbolicLink(atPath: target.path) { action = .skip }
                            } else if original.size == existing.size && abs(difference) <= tolerance {
                                action = .skip
                            }
                        default: break
                        }
                    }
                }
            }
            if action == .skip {
                skipCount += 1
            } else {
                targetCount += 1
                if original.kind == .file { byteCount += original.size }
            }
            entries.append(CopyEntry(source: source, target: target, original: original, existing: existing,
                                     action: action))
        }

        for source in sources {
            let original = try stamp(source)
            if mode == .move, original.device != (try stamp(source.deletingLastPathComponent())).device {
                throw CopyIssue("请选择磁盘内的项目进行移动 · \(source.path)")
            }
            try walk(source, destination.appendingPathComponent(source.lastPathComponent, isDirectory: false),
                     true, original.device)
        }
        return CopyPlan(destination: destination, destinationStamp: destinationStamp, entries: entries,
                        removals: removals, moveSources: mode == .move ? sources : [], verify: verify,
                        targetCount: targetCount, skipCount: skipCount, folderCount: folderCount, byteCount: byteCount)
    }

    private func hash(_ url: URL) throws -> SHA256.Digest {
        let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard fd >= 0 else { throw CopyIssue.posix("无法打开文件进行校验", url) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            try control.check()
            guard let data = try handle.read(upToCount: 2 * 1024 * 1024), !data.isEmpty else { break }
            digest.update(data: data)
        }
        return digest.finalize()
    }

    private func copyData(_ source: URL, _ staged: URL, sparse: Bool, bytes: @escaping (Int64) -> Void) throws {
        guard let state = copyfile_state_alloc() else { throw CopyIssue("无法分配复制状态。") }
        defer { copyfile_state_free(state) }
        let progress = NativeProgress(control: control, update: bytes)
        let callback = unsafeBitCast(NativeProgress.callback, to: UnsafeRawPointer.self)
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callback) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX),
                                 Unmanaged.passUnretained(progress).toOpaque()) == 0 else {
            throw CopyIssue("无法设置复制进度回调。")
        }
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
            | (sparse ? copyfile_flags_t(COPYFILE_DATA_SPARSE) : 0)
        let (result, code) = withExtendedLifetime(progress) {
            source.withUnsafeFileSystemRepresentation { from in
                staged.withUnsafeFileSystemRepresentation { to in
                    let result = copyfile(from!, to!, state, flags)
                    return (result, errno)
                }
            }
        }
        try control.check()
        if result != 0 { throw CopyIssue.posix("复制失败", source, code: code) }
    }

    private func tryClone(_ source: URL, to staged: URL) throws -> Bool {
        try control.check()
        let result = source.withUnsafeFileSystemRepresentation { from in
            staged.withUnsafeFileSystemRepresentation { to in
                copyfile(from!, to!, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE | COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL))
            }
        }
        if result == 0 { return true }
        if try FileStamp.read(staged) != nil { try fm.removeItem(at: staged) }
        return false
    }

    func execute(_ plan: CopyPlan, transfer: TransferSettings = TransferSettings(),
                 report: @escaping (CopyProgress) -> Void,
                 trash: ((URL) throws -> Void)? = nil) throws {
        let lookup = DiskLookup()
        let cloneSupported = transfer.clone &&
            (try? plan.destination.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning) == true
        var selectedModes: [dev_t: TransferMode] = [:]
        var diskProfiles: [dev_t: DiskProfile?] = [:]
        var buffer: UnsafeMutableRawPointer?
        defer { if let buffer { free(buffer) } }

        func profile(for url: URL, on device: dev_t) -> DiskProfile? {
            if let cached = diskProfiles[device] { return cached }
            let resolved = lookup.profile(for: url)
            diskProfiles[device] = .some(resolved)
            return resolved
        }

        func profiles(for entry: CopyEntry) -> (source: DiskProfile?, destination: DiskProfile?) {
            let destination = profile(for: plan.destination, on: plan.destinationStamp.device)
            return (profile(for: entry.source, on: entry.original.device), destination)
        }

        func scheduledMode(for entry: CopyEntry) -> TransferMode {
            guard transfer.mode == .automatic else { return transfer.mode }
            let device = entry.original.device
            if let selected = selectedModes[device] { return selected }
            let disks = profiles(for: entry)
            let selected = DiskLookup.choose(source: disks.source, destination: disks.destination,
                                             sameVolume: device == plan.destinationStamp.device)
            selectedModes[device] = selected
            return selected
        }

        func batchesVerification(for entry: CopyEntry) -> Bool {
            guard plan.verify, entry.original.kind == .file else { return false }
            if transfer.verification != .automatic { return transfer.verification == .batched }
            let disks = profiles(for: entry)
            return transfer.verification.resolve(source: disks.source, destination: disks.destination) == .batched
        }

        let moveToTrash = trash ?? { try fm.trashItem(at: $0, resultingItemURL: nil) }
        var directories = [plan.destination.path: plan.destinationStamp]
        let sourceDirectories = Dictionary(uniqueKeysWithValues: plan.entries
            .filter { $0.original.kind == .directory }.map { ($0.source.path, $0.original) })
        var createdDirectories: [CopyEntry] = []
        var written: [String: FileStamp] = [:]
        var bytes: Int64 = 0
        var completed = 0
        var verifiedBytes: Int64 = 0

        func checkParents(_ url: URL, in known: [String: FileStamp]) throws {
            var parent = url.deletingLastPathComponent()
            while let expected = known[parent.path] {
                guard expected.sameObject(as: try FileStamp.read(parent)) else {
                    throw CopyIssue("文件夹位置已改变 · \(parent.path)")
                }
                if parent.path == "/" { break }
                parent.deleteLastPathComponent()
            }
        }

        let willTrash = !plan.moveSources.isEmpty || !plan.removals.isEmpty
        var pending: [StagedCopy] = []
        var pendingBytes: Int64 = 0
        defer { for copy in pending { try? fm.removeItem(at: copy.directory) } }

        func announce(_ phase: String, for copy: StagedCopy) {
            report(CopyProgress(phase: phase, path: copy.entry.target.path, bytes: bytes,
                                completed: completed, verifiedBytes: verifiedBytes))
        }

        func recheckSource(_ copy: StagedCopy, expected: FileStamp, digest: SHA256.Digest?) throws {
            try checkParents(copy.entry.source, in: sourceDirectories)
            let current = try stamp(copy.entry.source)
            if current == expected { return }
            // APFS can change ctime without changing the file's content or permissions.
            guard !willTrash, expected.kind == .file, current.sameFileVersion(as: expected) else {
                throw CopyIssue("复制期间源项目发生变化 · \(copy.entry.source.path)")
            }
            let expectedDigest = try digest ?? hash(copy.payload)
            guard try hash(copy.entry.source) == expectedDigest, try stamp(copy.entry.source) == current else {
                throw CopyIssue("复制期间源项目发生变化 · \(copy.entry.source.path)")
            }
        }

        func publish(_ copy: StagedCopy, sourceStamp: FileStamp, digest: SHA256.Digest?) throws {
            let entry = copy.entry
            try control.check()
            try checkParents(entry.target, in: directories)
            try recheckSource(copy, expected: sourceStamp, digest: digest)
            guard try stamp(copy.payload) == copy.payloadStamp, try FileStamp.read(entry.target) == entry.existing else {
                throw CopyIssue("复制期间临时文件或目标项目发生变化 · \(entry.target.path)")
            }
            try control.check()
            let (renameResult, renameCode) = copy.payload.withUnsafeFileSystemRepresentation { from in
                entry.target.withUnsafeFileSystemRepresentation { to in
                    let result = entry.existing == nil
                        ? renamex_np(from!, to!, UInt32(RENAME_EXCL))
                        : rename(from!, to!)
                    return (result, errno)
                }
            }
            guard renameResult == 0 else { throw CopyIssue.posix("无法写入目标", entry.target, code: renameCode) }
            if !plan.moveSources.isEmpty { written[entry.target.path] = try stamp(entry.target) }
            completed += 1
            try? fm.removeItem(at: copy.directory)
        }

        func finishPending(batched: Bool) throws {
            guard !pending.isEmpty else { return }
            if plan.verify, pending[0].sourceStamp.kind == .file {
                let phase = batched ? "正在分批校验 SHA-256" : "正在校验 SHA-256"
                // Read all source digests first, then read back the staged destinations.
                let sourceChecks = try pending.map { copy -> (stamp: FileStamp, digest: SHA256.Digest) in
                    announce(phase + " · 源文件", for: copy)
                    try checkParents(copy.entry.source, in: sourceDirectories)
                    let checked = try stamp(copy.entry.source)
                    guard checked == copy.sourceStamp ||
                        (!willTrash && checked.sameFileVersion(as: copy.sourceStamp)) else {
                        throw CopyIssue("校验前源项目发生变化 · \(copy.entry.source.path)")
                    }
                    let digest = try hash(copy.entry.source)
                    try recheckSource(copy, expected: checked, digest: digest)
                    return (checked, digest)
                }
                for (copy, checked) in zip(pending, sourceChecks) {
                    announce(phase + " · 目标文件", for: copy)
                    try checkParents(copy.entry.target, in: directories)
                    guard try stamp(copy.payload) == copy.payloadStamp,
                          try hash(copy.payload) == checked.digest,
                          try stamp(copy.payload) == copy.payloadStamp else {
                        throw CopyIssue("SHA-256 校验失败 · \(copy.entry.target.path)")
                    }
                }
                for (copy, checked) in zip(pending, sourceChecks) {
                    try publish(copy, sourceStamp: checked.stamp, digest: checked.digest)
                    verifiedBytes += copy.sourceStamp.size
                    announce(phase, for: copy)
                }
            } else {
                for copy in pending {
                    try publish(copy, sourceStamp: copy.sourceStamp, digest: nil)
                    announce(copy.transferPhase, for: copy)
                }
            }
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
        }

        for entry in plan.entries {
            try control.check()
            try checkParents(entry.source, in: sourceDirectories)
            try checkParents(entry.target, in: directories)
            let sourceAtStart = try stamp(entry.source)
            // APFS can update ctime when a different clone of this file is removed.
            // Take a fresh stamp before copying and use its full timestamps during the transfer.
            let matches = !willTrash && entry.original.kind == .file
                ? sourceAtStart.sameFileVersion(as: entry.original)
                : sourceAtStart == entry.original
            guard matches else {
                throw CopyIssue("扫描后源项目发生变化 · \(entry.source.path)")
            }
            let current = try FileStamp.read(entry.target)
            if entry.original.kind == .directory {
                if let existing = entry.existing {
                    guard existing.sameObject(as: current) else {
                        throw CopyIssue("目标文件夹发生变化 · \(entry.target.path)")
                    }
                } else {
                    guard current == nil else { throw CopyIssue("出现新的目标项目 · \(entry.target.path)") }
                    try fm.createDirectory(at: entry.target, withIntermediateDirectories: false)
                    createdDirectories.append(entry)
                }
                directories[entry.target.path] = try stamp(entry.target)
                continue
            }
            guard current == entry.existing else { throw CopyIssue("目标项目发生变化 · \(entry.target.path)") }
            guard entry.action != .skip else { continue }
            let batched = batchesVerification(for: entry)
            let size = entry.original.kind == .file ? entry.original.size : 0
            if let previous = pending.last,
               !batched || previous.sourceStamp.device != entry.original.device
                   || size > VerificationMode.maximumBatchBytes - pendingBytes {
                try finishPending(batched: true)
            }
            let stagingDir = entry.target.deletingLastPathComponent()
                .appendingPathComponent(".swiftcopy-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            var enqueued = false
            defer { if !enqueued { try? fm.removeItem(at: stagingDir) } }
            let staged = stagingDir.appendingPathComponent("payload", isDirectory: false)
            let base = bytes
            let done = completed
            let verified = verifiedBytes
            let path = entry.target.path
            var transferPhase = "正在复制"
            if entry.original.kind == .link {
                try fm.createSymbolicLink(atPath: staged.path,
                                          withDestinationPath: fm.destinationOfSymbolicLink(atPath: entry.source.path))
            } else {
                let canClone = cloneSupported && entry.original.device == plan.destinationStamp.device
                let cloned = canClone ? try tryClone(entry.source, to: staged) : false
                if cloned {
                    transferPhase = "正在克隆"
                } else {
                    let nativeOnly = size < 4 * 1024 * 1024 || entry.original.needsNativeDataCopy
                    let selected: TransferMode = nativeOnly ? .native : scheduledMode(for: entry)
                    transferPhase = "正在复制 · " + selected.title
                    let phase = transferPhase
                    let update: (Int64) -> Void = { amount in
                        report(CopyProgress(phase: phase, path: path,
                                            bytes: base + min(amount, size), completed: done,
                                            verifiedBytes: verified))
                    }
                    update(0)
                    if selected == .native {
                        try copyData(entry.source, staged, sparse: entry.original.needsNativeDataCopy, bytes: update)
                    } else {
                        if buffer == nil { buffer = malloc(transfer.buffer.bytes) }
                        guard let buffer else { throw CopyIssue("无法分配复制缓冲区。") }
                        try BufferedTransfer(control: control, settings: transfer, mode: selected, buffer: buffer)
                            .copy(entry, original: sourceAtStart, to: staged, bytes: update)
                    }
                }
            }
            bytes += size
            let copy = StagedCopy(entry: entry, directory: stagingDir, payload: staged,
                                  sourceStamp: sourceAtStart, payloadStamp: try stamp(staged),
                                  transferPhase: transferPhase)
            pending.append(copy)
            pendingBytes += size
            enqueued = true
            if !batched || pending.count >= VerificationMode.maximumBatchFiles ||
                pendingBytes >= VerificationMode.maximumBatchBytes {
                try finishPending(batched: batched)
            } else {
                announce(transferPhase, for: copy)
            }
        }
        try finishPending(batched: true)

        for entry in createdDirectories.reversed() {
            try control.check()
            try checkParents(entry.target, in: directories)
            guard directories[entry.target.path]?.sameObject(as: try FileStamp.read(entry.target)) == true else {
                throw CopyIssue("目标文件夹发生变化 · \(entry.target.path)")
            }
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: entry.original.modification)],
                                 ofItemAtPath: entry.target.path)
        }

        if !plan.removals.isEmpty || !plan.moveSources.isEmpty {
            for entry in plan.entries {
                try control.check()
                try checkParents(entry.source, in: sourceDirectories)
                guard try stamp(entry.source) == entry.original else {
                    throw CopyIssue("源项目发生变化，已停止移入废纸篓 · \(entry.source.path)")
                }
            }
        }

        for removal in plan.removals {
            try control.check()
            try checkParents(removal.url, in: directories)
            guard try tree(removal.url) == removal.snapshot else {
                throw CopyIssue("多余项自扫描后发生变化 · \(removal.url.path)")
            }
            report(CopyProgress(phase: "正在移到废纸篓", path: removal.url.path, bytes: bytes,
                                completed: completed, verifiedBytes: verifiedBytes))
            try moveToTrash(removal.url)
        }

        if !plan.moveSources.isEmpty {
            var snapshots: [String: [URL: FileStamp]] = [:]
            var rootIndex = 0
            for entry in plan.entries {
                if !contains(plan.moveSources[rootIndex], entry.source) { rootIndex += 1 }
                snapshots[plan.moveSources[rootIndex].path, default: [:]][entry.source] = entry.original
                try control.check()
                try checkParents(entry.target, in: directories)
                let current = try FileStamp.read(entry.target)
                let intact: Bool
                if entry.original.kind == .directory {
                    intact = directories[entry.target.path]?.sameObject(as: current) == true
                } else {
                    intact = current != nil && written[entry.target.path] == current
                }
                guard intact else {
                    throw CopyIssue("目标项目发生变化，源项目保留原位 · \(entry.target.path)")
                }
            }
            for source in plan.moveSources {
                try control.check()
                guard try tree(source) == snapshots[source.path] else {
                    throw CopyIssue("源项目发生变化，已停止移动 · \(source.path)")
                }
                report(CopyProgress(phase: "正在移到废纸篓", path: source.path, bytes: bytes,
                                    completed: completed, verifiedBytes: verifiedBytes))
                try moveToTrash(source)
            }
        }
    }
}
