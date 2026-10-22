import Darwin
import Foundation
import MachO

/// Writes why the app died, and where, to a file the next launch sends to the laptop (through
/// SessionTrail). Covers Objective-C exceptions and the signals a crash raises (a Swift trap,
/// a bad memory access, an abort). A kill by the system leaves nothing here.
enum CrashCatcher {
    /// Opened up front: a signal handler can't safely open files or build strings.
    nonisolated(unsafe) private static var fd: Int32 = -1
    /// The app's load offset, so the addresses can be matched to symbols/build-N.
    nonisolated(unsafe) private static var header: UnsafeMutablePointer<CChar>?

    static func install(at url: URL) {
        fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        header = strdup("build \(build), slide 0x\(String(_dyld_get_image_vmaddr_slide(0), radix: 16))\n")
        NSSetUncaughtExceptionHandler { exception in
            let text = "Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "no reason")\n"
                + exception.callStackSymbols.joined(separator: "\n") + "\n\n"
            text.withCString { _ = Darwin.write(CrashCatcher.fd, $0, strlen($0)) }
        }
        for number in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(number) { CrashCatcher.signalled($0) }
        }
    }

    private static func signalled(_ number: Int32) {
        let label: StaticString = switch number {
        case SIGABRT: "Crashed: SIGABRT (abort)\n"
        case SIGSEGV: "Crashed: SIGSEGV (bad memory access)\n"
        case SIGBUS: "Crashed: SIGBUS (bad memory access)\n"
        case SIGILL: "Crashed: SIGILL (illegal instruction)\n"
        case SIGTRAP: "Crashed: SIGTRAP (Swift runtime trap)\n"
        default: "Crashed: SIGFPE (arithmetic)\n"
        }
        _ = Darwin.write(fd, label.utf8Start, label.utf8CodeUnitCount)
        if let header { _ = Darwin.write(fd, header, strlen(header)) }
        withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 128) { frames in
            let count = backtrace(frames.baseAddress!, 128)
            backtrace_symbols_fd(frames.baseAddress!, count, fd)
        }
        // Let the crash carry on as normal, so iOS still makes its own report.
        signal(number, SIG_DFL)
        raise(number)
    }
}
