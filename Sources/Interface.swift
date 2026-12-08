import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let ink = Color(red: 0.063, green: 0.095, blue: 0.122)
private let surface = Color(red: 0.092, green: 0.132, blue: 0.161)
private let field = Color(red: 0.070, green: 0.105, blue: 0.131)
private let mint = Color(red: 0.50, green: 0.91, blue: 0.76)
private let muted = Color(red: 0.64, green: 0.72, blue: 0.76)
private let line = Color.white.opacity(0.10)

private final class ProgressMailbox {
    private let lock = NSLock()
    private var latest: CopyProgress?

    func record(_ event: CopyProgress) {
        lock.lock()
        latest = event
        lock.unlock()
    }

    func take() -> CopyProgress? {
        lock.lock()
        defer { lock.unlock() }
        let event = latest
        latest = nil
        return event
    }
}

final class TransferStatus: ObservableObject {
    struct Snapshot {
        var phase: String
        var event: CopyProgress?
        var elapsed: TimeInterval = 0
        var liveBytesPerSecond: Double?
        var speedHistory: [TransferSpeedSample] = []

        var averageBytesPerSecond: Double? {
            guard let event, elapsed > 0 else { return nil }
            return Double(event.bytes) / elapsed
        }
    }

    @Published var snapshot = Snapshot(phase: "准备就绪")
}

final class WindowController: ObservableObject {
    @Published var sources: [URL] = [] { didSet { reset() } }
    @Published var destination: URL? { didSet { reset() } }
    @Published var mode: CopyMode = .difference { didSet { reset() } }
    @Published var verify = false { didSet { reset() } }
    @Published var transfer = TransferSettings()
    @Published var showTransfer = false
    @Published private(set) var plan: CopyPlan?
    @Published private(set) var active = false
    @Published private(set) var stopping = false
    @Published var error: String?
    @Published var showList = false
    @Published var confirmTrash = false

    let status = TransferStatus()
    private(set) var previewLines: [PreviewLine] = []
    private var speedMeter = TransferSpeedMeter()
    private var progressTimer: Timer?
    private var control: CopyControl?
    private let queue = DispatchQueue(label: "SwiftCopy.Transfer", qos: .userInitiated)

    deinit { progressTimer?.invalidate() }

    var ready: Bool { !sources.isEmpty && destination != nil && !active }
    var effectCount: Int {
        guard let plan else { return 0 }
        return plan.targetCount + plan.folderCount + plan.removals.count + plan.moveSources.count
    }

    private func reset() {
        plan = nil
        previewLines = []
        status.snapshot = .init(phase: "准备就绪")
    }

    func addSources(_ urls: [URL]) {
        guard !active else { return }
        var paths = Set(sources.map(\.path))
        sources += urls.filter { paths.insert($0.path).inserted }
    }

    func selectSources() {
        let picker = NSOpenPanel()
        picker.title = "添加源项目"
        picker.prompt = "添加"
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.resolvesAliases = false
        picker.begin { [weak self] response in
            if response == .OK { self?.addSources(picker.urls) }
        }
    }

    func selectDestination() {
        let picker = NSOpenPanel()
        picker.title = "选择目标文件夹"
        picker.prompt = "选择"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = destination
        picker.begin { [weak self] response in
            if response == .OK && self?.active == false { self?.destination = picker.url }
        }
    }

    func drop(_ providers: [NSItemProvider], asDestination: Bool) -> Bool {
        guard !active, !providers.isEmpty else { return false }
        let group = DispatchGroup()
        let receiver = DispatchQueue(label: "SwiftCopy.Drop")
        var received: [Int: URL] = [:]
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                receiver.sync {
                    if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        received[index] = url
                    }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !self.active else { return }
            let urls = receiver.sync { received.keys.sorted().compactMap { received[$0] } }
            if asDestination {
                guard urls.count == 1, let first = urls.first,
                      (try? first.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    self.error = "请拖入一个目标文件夹。"
                    return
                }
                self.destination = first
            } else {
                self.addSources(urls)
            }
        }
        return true
    }

    private func begin(_ title: String) -> CopyControl {
        let token = CopyControl()
        control = token
        speedMeter = TransferSpeedMeter()
        active = true
        stopping = false
        status.snapshot = .init(phase: title)
        return token
    }

    private func end(_ issue: Error?) {
        progressTimer?.invalidate()
        progressTimer = nil
        active = false
        stopping = false
        control = nil
        if let issue {
            var visible = status.snapshot
            let cancelled = issue is CancellationError
            visible.phase = cancelled ? "已取消" : "已停止"
            visible.liveBytesPerSecond = nil
            status.snapshot = visible
            if !cancelled { error = issue.localizedDescription }
        }
    }

    func cancel() {
        stopping = true
        var visible = status.snapshot
        visible.phase = "正在取消…"
        visible.liveBytesPerSecond = nil
        status.snapshot = visible
        control?.cancel()
    }

    func scan() {
        guard let destination, ready else { return }
        let sources = sources
        let mode = mode
        let verify = verify
        plan = nil
        previewLines = []
        let token = begin("正在扫描…")
        queue.async {
            do {
                let scanned = try CopyEngine(control: token)
                    .plan(sources: sources, destination: destination, mode: mode, verify: verify)
                let lines = PreviewLine.make(for: scanned)
                try token.check()
                DispatchQueue.main.async {
                    self.previewLines = lines
                    self.plan = scanned
                    self.status.snapshot = .init(phase: self.effectCount == 0 ? "没有需要处理的项目" : "预览已就绪")
                    self.end(nil)
                }
            } catch {
                DispatchQueue.main.async { self.end(error) }
            }
        }
    }

    private func recordProgress(_ event: CopyProgress?, elapsed: TimeInterval, finished: Bool = false) {
        let speed = speedMeter.record(bytes: event?.bytes ?? 0, at: elapsed)
        guard let event else { return }
        status.snapshot = .init(phase: event.phase, event: event, elapsed: elapsed,
                                liveBytesPerSecond: finished ? nil : speed, speedHistory: speedMeter.history)
    }

    func run() {
        guard let plan, let destination, ready, effectCount > 0 else { return }
        let sources = sources
        let mode = mode
        let verify = verify
        let transfer = transfer
        let token = begin("正在复查预览…")
        let started = DispatchTime.now()
        let mailbox = ProgressMailbox()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, !self.stopping else { return }
            let event = mailbox.take() ?? self.status.snapshot.event
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            self.recordProgress(event, elapsed: elapsed)
        }
        timer.tolerance = 0.04
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
        queue.async {
            do {
                let engine = CopyEngine(control: token)
                let current = try engine.plan(sources: sources, destination: destination, mode: mode, verify: verify)
                guard current == plan else { throw CopyIssue("源或目标已变化，请重新扫描并检查预览。") }
                try engine.execute(plan, transfer: transfer, report: mailbox.record)
                let duration = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                DispatchQueue.main.async {
                    let completed = CopyProgress(phase: "已完成", path: "", bytes: plan.byteCount,
                                                 completed: plan.targetCount,
                                                 verifiedBytes: plan.verify ? plan.byteCount : 0)
                    self.recordProgress(completed, elapsed: duration, finished: true)
                    self.end(nil)
                }
            } catch {
                let duration = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                DispatchQueue.main.async {
                    let event = mailbox.take() ?? self.status.snapshot.event
                    self.recordProgress(event, elapsed: duration, finished: true)
                    self.previewLines = []
                    self.plan = nil
                    self.end(error)
                }
            }
        }
    }
}

private struct Panel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content.padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(line) }
    }
}

private struct CompactButton: ButtonStyle {
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        Content(configuration: configuration, primary: primary)
    }

    private struct Content: View {
        @Environment(\.isEnabled) private var enabled
        let configuration: ButtonStyle.Configuration
        let primary: Bool

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 15)
                .frame(height: 35)
                .foregroundColor(primary && enabled ? ink : enabled ? .white : muted)
                .background(primary && enabled ? mint : .white.opacity(enabled ? 0.08 : 0.035),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(line) }
                .opacity(configuration.isPressed ? 0.7 : 1)
        }
    }
}

struct CopyWindow: View {
    @StateObject private var model = WindowController()
    @State private var sourceDrop = false
    @State private var destinationDrop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            HStack(alignment: .top, spacing: 14) {
                sourcePanel
                destinationPanel
            }
            options
            CopyStatusView(status: model.status, plan: model.plan, active: model.active)
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 25).padding(.top, 17).padding(.bottom, 19)
        .frame(minWidth: 720, idealWidth: 850, minHeight: 530, idealHeight: 550)
        .background(ink)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .tint(mint)
        .sheet(isPresented: $model.showTransfer) {
            TransferSheet(settings: $model.transfer)
        }
        .sheet(isPresented: $model.showList) {
            if let plan = model.plan { PlanSheet(destination: plan.destination, lines: model.previewLines) }
        }
        .alert("操作已停止", isPresented: Binding(get: { model.error != nil },
                                                set: { if !$0 { model.error = nil } })) {
            Button("好", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .alert(model.mode == .mirror ? "执行镜像同步？" : "移动源项目？", isPresented: $model.confirmTrash) {
            Button("取消", role: .cancel) {}
            Button(model.mode == .mirror ? "执行同步" : "执行移动", role: .destructive) { model.run() }
        } message: {
            if let plan = model.plan {
                Text(model.mode == .mirror
                     ? "目标中的 \(plan.removals.count) 个多余项目将移到废纸篓。"
                     : "成功复制后，\(plan.moveSources.count) 个源项目将移到废纸篓。")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 13).fill(mint)
                Image(systemName: "arrow.right.to.line.compact").font(.system(size: 22, weight: .bold))
                    .foregroundStyle(ink)
            }
            .frame(width: 45, height: 45)
            VStack(alignment: .leading, spacing: 3) {
                Text("SwiftCopy").font(.system(size: 27, weight: .bold, design: .rounded))
                Text("文件复制与同步").font(.system(size: 12, weight: .medium)).foregroundStyle(muted)
            }
            Spacer()
            Button {
                model.showTransfer = true
            } label: {
                Label("传输设置 · \(model.transfer.mode.title)", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(CompactButton())
            .disabled(model.active)
        }
        .padding(.bottom, 2)
    }

    private func section(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
            .foregroundStyle(mint)
    }

    private var sourcePanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    section("源项目", icon: "square.stack")
                    Spacer()
                    Button {
                        model.selectSources()
                    } label: {
                        Label("添加", systemImage: "plus")
                    }
                    .buttonStyle(.borderless).disabled(model.active)
                }
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(field)
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(sourceDrop ? mint : line, style: StrokeStyle(lineWidth: 1, dash: model.sources.isEmpty ? [4, 4] : []))
                    if model.sources.isEmpty {
                        Button {
                            model.selectSources()
                        } label: {
                            VStack(spacing: 7) {
                                Image(systemName: "tray.and.arrow.down").font(.system(size: 23, weight: .light))
                                Text("拖入文件或文件夹").font(.system(size: 12, weight: .medium))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(muted).disabled(model.active)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 7) {
                                ForEach(model.sources, id: \.self) { url in
                                    HStack {
                                        Text(url.lastPathComponent).font(.system(size: 12, weight: .medium))
                                            .lineLimit(1).truncationMode(.middle).help(url.path)
                                        Spacer()
                                        Button {
                                            model.sources.removeAll { $0.path == url.path }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill").foregroundStyle(muted)
                                        }
                                        .buttonStyle(.plain).disabled(model.active)
                                        .accessibilityLabel("移除 \(url.lastPathComponent)")
                                    }
                                }
                            }.padding(10)
                        }
                    }
                }
                .frame(height: 106)
                .onDrop(of: [.fileURL], isTargeted: $sourceDrop) { model.drop($0, asDestination: false) }
            }
        }
    }

    private var destinationPanel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    section("目标文件夹", icon: "folder")
                    Spacer()
                    Button(model.destination == nil ? "选择…" : "更换…") { model.selectDestination() }
                        .buttonStyle(.borderless).disabled(model.active)
                }
                Button {
                    model.selectDestination()
                } label: {
                    VStack(spacing: 7) {
                        Image(systemName: model.destination == nil ? "folder.badge.plus" : "folder.fill")
                            .font(.system(size: 23, weight: .light))
                            .foregroundStyle(model.destination == nil ? muted : mint)
                        if let destination = model.destination {
                            Text(destination.lastPathComponent).font(.system(size: 13, weight: .semibold))
                                .lineLimit(1).truncationMode(.middle)
                            Text(destination.path).font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(muted).lineLimit(1).truncationMode(.middle)
                        } else {
                            Text("拖入目标文件夹").font(.system(size: 12, weight: .medium)).foregroundStyle(muted)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(model.active)
                .frame(height: 106)
                .background(field, in: RoundedRectangle(cornerRadius: 9))
                .overlay {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(destinationDrop ? mint : line,
                       style: StrokeStyle(lineWidth: 1, dash: model.destination == nil ? [4, 4] : []))
                }
                .onDrop(of: [.fileURL], isTargeted: $destinationDrop) { model.drop($0, asDestination: true) }
                .help(model.destination?.path ?? "选择目标文件夹")
            }
        }
    }

    private var options: some View {
        Panel {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("模式", selection: $model.mode) {
                        ForEach(CopyMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }
                    .frame(width: 200)
                    Text(model.mode.detail).font(.system(size: 11)).foregroundStyle(muted)
                }
                Spacer(minLength: 0)
                Divider().frame(height: 39)
                Toggle("复制后校验", isOn: $model.verify)
                    .toggleStyle(.checkbox)
                    .help("使用 SHA-256 比对源文件与本次写入的文件。")
            }
            .disabled(model.active)
        }
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if model.plan != nil {
                Button("查看明细") { model.showList = true }
                    .buttonStyle(CompactButton()).disabled(model.active)
            }
            Spacer()
            if model.active {
                Button("取消任务") { model.cancel() }
                    .buttonStyle(CompactButton()).disabled(model.stopping)
            } else {
                Button("扫描并预览") { model.scan() }
                    .buttonStyle(CompactButton(primary: model.plan == nil)).disabled(!model.ready)
                if model.plan != nil && model.status.snapshot.phase != "已完成" {
                    Button(model.mode == .mirror ? "开始同步" : model.mode == .move ? "开始移动" : "开始复制") {
                        if model.mode.usesTrash { model.confirmTrash = true } else { model.run() }
                    }
                    .buttonStyle(CompactButton(primary: true))
                    .disabled(!model.ready || model.effectCount == 0)
                }
            }
        }
    }
}

private struct CopyStatusView: View {
    @ObservedObject var status: TransferStatus
    let plan: CopyPlan?
    let active: Bool

    private var snapshot: TransferStatus.Snapshot { status.snapshot }

    private var fraction: Double {
        guard let plan = plan, let progress = snapshot.event else { return 0 }
        if snapshot.phase == "已完成" { return 1 }
        if plan.byteCount > 0 {
            let copied = Double(progress.bytes) / Double(plan.byteCount)
            if plan.verify {
                let verified = Double(progress.verifiedBytes) / Double(plan.byteCount)
                return min(1, (copied + verified) / 2)
            }
            return min(1, copied)
        }
        if plan.targetCount > 0 { return Double(progress.completed) / Double(plan.targetCount) }
        return 0
    }

    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if active {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: snapshot.phase == "已完成" ? "checkmark.circle.fill" : "circle.dotted")
                            .foregroundStyle(mint)
                    }
                    Text(snapshot.phase).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let average = snapshot.averageBytesPerSecond {
                        HStack(spacing: 12) {
                            Text("实时 \(formatRate(snapshot.liveBytesPerSecond))")
                                .foregroundStyle(snapshot.liveBytesPerSecond == nil ? muted : mint)
                                .help("最近 1 秒内处理的逻辑字节速率。")
                            Text("平均 \(formatRate(average))")
                                .help("本次任务的逻辑字节数除以执行耗时，包含复查和启用的校验。")
                            Text(snapshot.elapsed < 1
                                 ? "\(snapshot.elapsed.formatted(.number.precision(.fractionLength(2)))) 秒"
                                 : "\(Int(snapshot.elapsed)) 秒")
                        }
                        .font(.system(size: 11, design: .monospaced)).monospacedDigit().foregroundStyle(muted)
                    }
                }
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.085))
                        Capsule().fill(mint).frame(width: geometry.size.width * fraction)
                    }
                }
                .frame(height: 5)
                .accessibilityLabel(plan?.verify == true ? "复制和校验进度" : "复制进度")
                .accessibilityValue("\(Int(fraction * 100))%")
                if let plan = plan {
                    let done = snapshot.event?.completed ?? 0
                    HStack(spacing: 14) {
                        Text("文件 \(done)/\(plan.targetCount)")
                        Text("新建目录 \(plan.folderCount)")
                        Text("跳过 \(plan.skipCount)")
                        if !plan.removals.isEmpty || !plan.moveSources.isEmpty {
                            Text("移到废纸篓 \(plan.removals.count + plan.moveSources.count)")
                        }
                        Spacer()
                        Text(formatBytes(plan.byteCount))
                    }.font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(muted)
                }
                if snapshot.speedHistory.count > 1 {
                    TransferSpeedChart(samples: snapshot.speedHistory)
                }
                if let path = snapshot.event?.path, !path.isEmpty {
                    Text(path).font(.system(size: 10, design: .monospaced)).foregroundStyle(muted)
                        .lineLimit(1).truncationMode(.middle).help(path)
                } else if plan == nil {
                    Text("添加源项目和目标文件夹后，可扫描并预览。")
                        .font(.system(size: 11)).foregroundStyle(muted)
                }
            }
        }
    }
}

private struct TransferSpeedChart: View {
    let samples: [TransferSpeedSample]

    private var latest: TimeInterval { samples.last?.elapsed ?? 0 }
    private var span: TimeInterval { min(TransferSpeedMeter.historyWindow, max(1, latest.rounded(.up))) }
    private var peak: Double { samples.map(\.bytesPerSecond).max() ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("实时速度 · 最近 \(Int(span)) 秒")
                Spacer()
                Text("峰值 \(formatRate(peak))").monospacedDigit()
            }
            .font(.system(size: 10, weight: .medium)).foregroundStyle(muted)

            Canvas { context, size in
                let left = max(0, latest - span)
                let right = left + span
                let scale = max(1, peak)
                let baseline = size.height - 1
                let points = samples.map { sample in
                    CGPoint(x: (sample.elapsed - left) / (right - left) * size.width,
                            y: baseline - sample.bytesPerSecond / scale * (baseline - 2))
                }
                guard let first = points.first, let last = points.last else { return }
                var grid = Path()
                for y in [CGFloat(1), baseline / 2, baseline] {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(line), lineWidth: 1)

                var trace = Path()
                trace.addLines(points)
                var fill = trace
                fill.addLine(to: CGPoint(x: last.x, y: baseline))
                fill.addLine(to: CGPoint(x: first.x, y: baseline))
                fill.closeSubpath()
                context.fill(fill, with: .color(mint.opacity(0.13)))
                context.stroke(trace, with: .color(mint), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
            .frame(height: 42)
            .clipped()
            .accessibilityHidden(true)
        }
        .help("每个点表示最近 1 秒的逻辑传输速率。同卷 APFS 克隆按逻辑字节计入。")
    }
}

private func formatRate(_ bytesPerSecond: Double?) -> String {
    guard let bytesPerSecond, let wholeBytes = Int64(exactly: bytesPerSecond.rounded(.down)) else { return "—" }
    return wholeBytes == 0 ? "0 B/s" : "\(formatBytes(wholeBytes))/s"
}

private struct TransferSheet: View {
    @Binding var settings: TransferSettings
    @Environment(\.dismiss) private var dismiss

    private var description: String {
        switch settings.mode {
        case .automatic: return "同一机械盘分批读写，已识别的 SSD 或独立磁盘并行读写。"
        case .batched: return "先读满缓冲区，再集中写入。适合同一机械盘的不同分区。"
        case .parallel: return "读取和写入各用一个线程，通过有界缓冲队列交接。"
        case .native: return "由 macOS 管理数据复制。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Text("传输设置").font(.system(size: 21, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(CompactButton(primary: true))
            }
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("读写调度", selection: $settings.mode) {
                        ForEach(TransferMode.allCases) { mode in Text(mode.title).tag(mode) }
                    }
                    Text(description).font(.system(size: 11)).foregroundStyle(muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    Picker("缓冲上限", selection: $settings.buffer) {
                        ForEach(TransferBuffer.allCases) { size in Text("\(size.rawValue) MiB").tag(size) }
                    }
                    .disabled(settings.mode == .native)
                    Toggle("大文件减少系统缓存占用", isOn: $settings.noCache)
                        .disabled(settings.mode == .native)
                        .help("对分批或并行复制使用 macOS 的 F_NOCACHE。")
                    Toggle("优先使用同卷 APFS 克隆", isOn: $settings.clone)
                    Text("克隆成功时无需搬运数据。小文件和稀疏文件使用系统复制。")
                        .font(.system(size: 11)).foregroundStyle(muted)
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("校验调度", selection: $settings.verification) {
                            ForEach(VerificationMode.allCases) { mode in Text(mode.title).tag(mode) }
                        }
                        Text("启用复制后校验时生效。自动模式识别到同一机械盘时分批校验。")
                            .font(.system(size: 11)).foregroundStyle(muted)
                        if settings.verification == .batched {
                            Text("每批最多 64 个文件或 256 MiB。超过上限的单个文件单独校验。")
                                .font(.system(size: 11)).foregroundStyle(muted)
                        }
                    }
                }
            }
        }
        .padding(22).frame(width: 500).background(ink).preferredColorScheme(.dark)
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct PreviewLine: Identifiable {
    let id: Int
    let action: CopyAction
    let url: URL

    static func make(for plan: CopyPlan) -> [Self] {
        var lines: [Self] = []
        func append(_ action: CopyAction, _ url: URL) {
            lines.append(Self(id: lines.count, action: action, url: url))
        }
        for removal in plan.removals { append(.trash, removal.url) }
        for source in plan.moveSources { append(.trash, source) }
        for entry in plan.entries where entry.action != .folder || entry.existing == nil {
            append(entry.action, entry.target)
        }
        return lines
    }
}

private struct PlanSheet: View {
    let destination: URL
    let lines: [PreviewLine]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("任务明细").font(.system(size: 20, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(CompactButton(primary: true))
            }
            Text(destination.path).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(muted).lineLimit(2).textSelection(.enabled)
            List(lines) { item in
                let path = item.url.path
                HStack(spacing: 14) {
                    Text(item.action.rawValue).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(item.action == .trash ? .orange : muted)
                        .frame(width: 82, alignment: .leading)
                    Text(path).lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).help(path)
                }
                .padding(.vertical, 3)
            }
            .overlay { if lines.isEmpty { Text("没有需要处理的项目").foregroundStyle(muted) } }
        }
        .padding(20).frame(width: 700, height: 470).background(ink).preferredColorScheme(.dark)
    }
}

@main
struct SwiftCopyApp: App {
    var body: some Scene {
        Window("SwiftCopy", id: "main") {
            CopyWindow()
        }
        .windowToolbarStyle(.unifiedCompact)
        .defaultSize(width: 850, height: 550)
        .windowResizability(.contentMinSize)
    }
}
