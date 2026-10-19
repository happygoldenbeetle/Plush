import SwiftUI
import Darwin
import os

/// The app's own memory use, read from the kernel — the same "physical footprint" number Xcode's
/// memory gauge shows, so it can be checked on the phone without a Mac.
enum MemoryUsage {
    /// Settings → App → "Show memory meter".
    static let showMeterKey = "HGShowMemoryMeter"

    /// Our task's port, looked up once (`mach_task_self_` is a global var Swift 6 won't read).
    private static let task = task_self_trap()

    /// Bytes this app is using right now.
    static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Bytes iOS will still let the app use before it's closed for using too much.
    static var headroom: UInt64 { UInt64(os_proc_available_memory()) }

    static func format(_ bytes: UInt64?) -> String {
        guard let bytes else { return "–" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    /// "84 MB used · 2.1 GB free"
    static var summary: String {
        "\(format(footprint())) used · \(format(headroom)) free"
    }
}

/// Small floating readout that refreshes every second, for watching memory while browsing.
struct MemoryMeter: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Label(MemoryUsage.summary, systemImage: "memorychip")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)
        }
        .allowsHitTesting(false)
        .accessibilityLabel("Memory meter")
    }
}
