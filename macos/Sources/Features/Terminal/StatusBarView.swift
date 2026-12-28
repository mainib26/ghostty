import SwiftUI
import Darwin

/// Beles fork: a live status bar at the bottom of every terminal window.
/// Project + git branch of the focused pane, CPU sparkline, RAM bar, network
/// throughput and running Claude agents. One shared sampler for all windows.
final class SystemMonitor: ObservableObject {
    static let shared = SystemMonitor()

    @Published private(set) var ramUsed: UInt64 = 0
    @Published private(set) var swap: UInt64 = 0
    @Published private(set) var cpu: Double = 0
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var rxRate: Double = 0
    @Published private(set) var txRate: Double = 0
    @Published private(set) var agents = 0
    @Published private(set) var agentsBusy = 0
    @Published private(set) var diskFree: Int64 = 0
    @Published private(set) var diskTotal: Int64 = 0
    let ramTotal: UInt64 = ProcessInfo.processInfo.physicalMemory

    var ramFraction: Double { ramTotal == 0 ? 0 : min(1, Double(ramUsed) / Double(ramTotal)) }
    var diskUsedFraction: Double { diskTotal == 0 ? 0 : min(1, 1 - Double(diskFree) / Double(diskTotal)) }

    private static let interval: TimeInterval = 2
    private static let historyLength = 40
    private var timer: Timer?
    private var lastTicks: (busy: UInt64, total: UInt64)?
    private var lastNet: (rx: UInt64, tx: UInt64, at: Date)?
    private var tick = 0
    private let claudePath = (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/claude")

    private init() {
        sample()
        // ponytail: fixed 2s cadence (agents every 10s); make configurable if anyone asks.
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in self?.sample() }
        timer?.tolerance = 0.5
    }

    private func sample() {
        sampleRAM()
        sampleCPU()
        sampleNet()
        if tick % 5 == 0 { sampleAgents() }
        if tick % 15 == 0 { sampleDisk() }
        tick += 1
    }

    private func sampleRAM() {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(stats.internal_page_count) &- UInt64(stats.purgeable_count)
        ramUsed = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page

        var sw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &sw, &size, nil, 0) == 0 { swap = sw.xsu_used }
    }

    private func sampleCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let user = UInt64(info.cpu_ticks.0), sys = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + sys + nice, total = busy + idle
        if let last = lastTicks, total > last.total {
            cpu = Double(busy &- last.busy) / Double(total - last.total)
            cpuHistory.append(cpu)
            if cpuHistory.count > Self.historyLength { cpuHistory.removeFirst() }
        }
        lastTicks = (busy, total)
    }

    private func sampleNet() {
        var rx: UInt64 = 0, tx: UInt64 = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return }
        defer { freeifaddrs(ifap) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = ifa.ifa_data else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            rx += UInt64(d.ifi_ibytes); tx += UInt64(d.ifi_obytes)
        }
        let now = Date()
        if let last = lastNet {
            let dt = now.timeIntervalSince(last.at)
            // Counters are 32-bit per interface and can wrap; drop negative deltas.
            if dt > 0, rx >= last.rx, tx >= last.tx {
                rxRate = Double(rx - last.rx) / dt
                txRate = Double(tx - last.tx) / dt
            }
        }
        lastNet = (rx, tx, now)
    }

    /// Free space as Finder reports it (counts purgeable space as available).
    private func sampleDisk() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity else { return }
        diskFree = free
        diskTotal = Int64(total)
    }

    private func sampleAgents() {
        let path = claudePath
        guard FileManager.default.isExecutableFile(atPath: path) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["agents", "--json"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let busy = list.filter { ($0["status"] as? String) == "busy" }.count
            DispatchQueue.main.async {
                self?.agents = list.count
                self?.agentsBusy = busy
            }
        }
    }
}

/// Repo name + branch for a directory, read straight from .git (no git process).
private func gitInfo(for url: URL?) -> (project: String, branch: String?)? {
    guard var dir = url?.standardizedFileURL else { return nil }
    let fm = FileManager.default
    while dir.path != "/" {
        let dotGit = dir.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
            var gitDir = dotGit
            if !isDir.boolValue,  // worktree: ".git" is a file "gitdir: <path>"
               let s = try? String(contentsOf: dotGit, encoding: .utf8),
               let line = s.split(separator: "\n").first, line.hasPrefix("gitdir: ") {
                gitDir = URL(fileURLWithPath: String(line.dropFirst(8)), relativeTo: dir)
            }
            let head = (try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var branch: String?
            if let head {
                branch = head.hasPrefix("ref: refs/heads/") ? String(head.dropFirst(16)) : String(head.prefix(7))
            }
            return (dir.lastPathComponent, branch)
        }
        dir.deleteLastPathComponent()
    }
    return (url?.lastPathComponent ?? "", nil)
}

private struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let n = max(values.count, 2)
            let step = geo.size.width / CGFloat(n - 1)
            let pts = values.enumerated().map { i, v in
                CGPoint(x: CGFloat(i) * step, y: geo.size.height * (1 - CGFloat(min(max(v, 0), 1))))
            }
            ZStack {
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: CGPoint(x: f.x, y: geo.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: pts.last!.x, y: geo.size.height))
                    p.closeSubpath()
                }
                .fill(color.opacity(0.25))
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: f)
                    pts.dropFirst().forEach { p.addLine(to: $0) }
                }
                .stroke(color, lineWidth: 1)
            }
        }
    }
}

struct StatusBarView: View {
    let pwd: URL?
    @ObservedObject private var mon = SystemMonitor.shared

    private static let sage = Color(red: 0x74/255, green: 0x8C/255, blue: 0x68/255)
    private static let ochre = Color(red: 0xC8/255, green: 0x95/255, blue: 0x6A/255)
    private static let red = Color(red: 0xB5/255, green: 0x52/255, blue: 0x4A/255)

    /// Disk turns ochre under 50 GB free and red under 20 GB.
    private var diskTint: Color {
        let free = Double(mon.diskFree) / 1_073_741_824
        return free > 50 ? Self.sage : (free > 20 ? Self.ochre : Self.red)
    }

    private func tint(_ f: Double) -> Color { f < 0.70 ? Self.sage : (f < 0.85 ? Self.ochre : Self.red) }
    private func gb(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / 1_073_741_824) }
    private func rate(_ bps: Double) -> String {
        switch bps {
        case ..<1024: return "\(Int(bps)) B/s"
        case ..<1_048_576: return String(format: "%.0f KB/s", bps / 1024)
        default: return String(format: "%.1f MB/s", bps / 1_048_576)
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            if let git = gitInfo(for: pwd), !git.project.isEmpty {
                HStack(spacing: 5) {
                    Circle().fill(Self.sage).frame(width: 6, height: 6)
                    Text(git.project).fontWeight(.semibold).foregroundColor(.primary.opacity(0.8))
                    if let b = git.branch {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 9))
                        Text(b).lineLimit(1).truncationMode(.middle)
                    }
                }
                .help(pwd?.path ?? "")
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Text("CPU").fontWeight(.semibold)
                Sparkline(values: mon.cpuHistory, color: tint(mon.cpu)).frame(width: 60, height: 12)
                Text("\(Int(mon.cpu * 100))%").monospacedDigit().frame(width: 30, alignment: .trailing)
            }
            .help("CPU, last 80 seconds")

            HStack(spacing: 5) {
                Text("RAM").fontWeight(.semibold)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.12))
                        Capsule().fill(tint(mon.ramFraction)).frame(width: geo.size.width * mon.ramFraction)
                    }
                }
                .frame(width: 70, height: 5)
                Text("\(gb(mon.ramUsed))/\(gb(mon.ramTotal)) GB").monospacedDigit()
                if mon.swap > 0 {
                    Text("swap \(gb(mon.swap))").foregroundColor(Self.ochre).monospacedDigit()
                }
            }
            .help("Memory used (app + wired + compressed)")

            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                HStack(spacing: 5) {
                    Text("DISK").fontWeight(.semibold)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.12))
                            Capsule().fill(diskTint).frame(width: geo.size.width * mon.diskUsedFraction)
                        }
                    }
                    .frame(width: 50, height: 5)
                    Text("\(gb(UInt64(max(mon.diskFree, 0)))) GB free").monospacedDigit()
                }
            }
            .buttonStyle(.plain)
            .help("Disk space. Click for macOS Storage; run `space` (Cmd+Shift+X) to clear caches and build files")

            HStack(spacing: 3) {
                Image(systemName: "arrow.down").font(.system(size: 8, weight: .bold))
                Text(rate(mon.rxRate)).monospacedDigit().frame(width: 58, alignment: .leading)
                Image(systemName: "arrow.up").font(.system(size: 8, weight: .bold))
                Text(rate(mon.txRate)).monospacedDigit().frame(width: 58, alignment: .leading)
            }
            .help("Network throughput")

            HStack(spacing: 4) {
                Image(systemName: "sparkles").foregroundColor(mon.agentsBusy > 0 ? Self.ochre : nil)
                Text(mon.agents == 1 ? "1 agent" : "\(mon.agents) agents")
                if mon.agentsBusy > 0 { Text("· \(mon.agentsBusy) busy").foregroundColor(Self.ochre) }
            }
            .help("Claude sessions running (claude agents)")
        }
        .font(.system(size: 10.5))
        .foregroundColor(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5) }
        .animation(.easeOut(duration: 0.4), value: mon.ramUsed)
    }
}
