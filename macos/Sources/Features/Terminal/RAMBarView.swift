import SwiftUI
import Darwin

/// Wild Beles fork: a thin live RAM bar pinned to the bottom of every terminal window.
/// "Used" matches Activity Monitor: app memory + wired + compressed.
final class RAMMonitor: ObservableObject {
    static let shared = RAMMonitor()

    @Published private(set) var used: UInt64 = 0
    @Published private(set) var swap: UInt64 = 0
    let total: UInt64 = ProcessInfo.processInfo.physicalMemory

    var fraction: Double { total == 0 ? 0 : min(1, Double(used) / Double(total)) }

    private var timer: Timer?

    private init() {
        sample()
        // One shared timer for all windows. ponytail: fixed 2s, make configurable if anyone asks.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() }
        timer?.tolerance = 0.5
    }

    private func sample() {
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
        used = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page

        var sw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &sw, &size, nil, 0) == 0 { swap = sw.xsu_used }
    }
}

struct RAMBarView: View {
    @ObservedObject private var ram = RAMMonitor.shared

    private static let sage = Color(red: 0x74/255, green: 0x8C/255, blue: 0x68/255)
    private static let ochre = Color(red: 0xC8/255, green: 0x95/255, blue: 0x6A/255)
    private static let red = Color(red: 0xB5/255, green: 0x52/255, blue: 0x4A/255)

    private var tint: Color {
        switch ram.fraction {
        case ..<0.70: return Self.sage
        case ..<0.85: return Self.ochre
        default: return Self.red
        }
    }

    private func gb(_ b: UInt64) -> String { String(format: "%.1f", Double(b) / 1_073_741_824) }

    var body: some View {
        HStack(spacing: 8) {
            Text("RAM").fontWeight(.semibold)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(tint).frame(width: geo.size.width * ram.fraction)
                }
            }
            .frame(height: 5)
            Text("\(gb(ram.used)) / \(gb(ram.total)) GB · \(Int(ram.fraction * 100))%")
                .monospacedDigit()
            if ram.swap > 0 {
                Text("swap \(gb(ram.swap)) GB").foregroundColor(Self.ochre).monospacedDigit()
            }
        }
        .font(.system(size: 10.5))
        .foregroundColor(.secondary)
        .padding(.horizontal, 10)
        .frame(height: 20)
        .background(.ultraThinMaterial)
        .animation(.easeOut(duration: 0.4), value: ram.used)
        .help("Memory used (app + wired + compressed), updated every 2s")
    }
}
