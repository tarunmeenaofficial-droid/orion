import Foundation
import MachO
import MetricKit

/// Makes crashes diagnosable without a Mac: on the next launch the previous crash (iOS MetricKit
/// report, or the Objective-C exception text) is written to the log, which is forwarded to the PC's
/// agent.log. Frames are "binary+offset"; they are symbolicated with the build's dSYM.
final class CrashReporter: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashReporter()

    private static var exceptionFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("last-exception.txt")
    }
    private static let reportedKey = "crash.reported"

    func start() {
        if let s = try? String(contentsOf: Self.exceptionFile, encoding: .utf8) {
            for line in s.split(separator: "\n").prefix(40) { Log.error("previous crash (exception): \(line)") }
            try? FileManager.default.removeItem(at: Self.exceptionFile)
        }
        NSSetUncaughtExceptionHandler { e in
            let text = "\(e.name.rawValue): \(e.reason ?? "")\n" + e.callStackSymbols.prefix(30).joined(separator: "\n")
            try? text.write(to: CrashReporter.exceptionFile, atomically: true, encoding: .utf8)
        }
        RunHealth.reportPreviousRun()
        MXMetricManager.shared.add(self)
        handle(MXMetricManager.shared.pastDiagnosticPayloads)
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        Log.info("app start (build \(v), \(Self.mainBinaryUUID ?? "no uuid"))")
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) { handle(payloads) }

    private func handle(_ payloads: [MXDiagnosticPayload]) {
        var seen = Set(UserDefaults.standard.stringArray(forKey: Self.reportedKey) ?? [])
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                let key = "\(p.timeStampEnd.timeIntervalSince1970)-\(c.signal?.intValue ?? 0)-\(c.exceptionType?.intValue ?? 0)"
                if seen.contains(key) { continue }
                seen.insert(key)
                var head = "previous crash at \(p.timeStampEnd): exceptionType \(c.exceptionType?.intValue ?? -1) code \(c.exceptionCode?.intValue ?? -1) signal \(c.signal?.intValue ?? -1)"
                if let r = c.terminationReason { head += " termination: \(r)" }
                if #available(iOS 17.0, *), let er = c.exceptionReason { head += " reason: \(er.composedMessage)" }
                if let vm = c.virtualMemoryRegionInfo { head += " vm: \(vm.prefix(200))" }
                Log.error(head)
                for line in Self.frames(c.callStackTree.jsonRepresentation()) { Log.error("previous crash stack: \(line)") }
            }
        }
        UserDefaults.standard.set(Array(seen.suffix(50)), forKey: Self.reportedKey)
    }

    /// Flattens the crashed thread's call stack into short "binary+0xoffset" lines.
    private static func frames(_ json: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]] else { return [] }
        let thread = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks.first
        var out: [String] = []
        var frame = (thread?["callStackRootFrames"] as? [[String: Any]])?.first
        while let f = frame, out.count < 40 {
            let name = f["binaryName"] as? String ?? "?"
            let off = (f["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0
            out.append("\(name)+0x\(String(off, radix: 16))")
            frame = (f["subFrames"] as? [[String: Any]])?.first
        }
        return stride(from: 0, to: out.count, by: 8).map { out[$0..<min($0 + 8, out.count)].joined(separator: " ") }
    }

    /// UUID of the app binary (to pick the matching dSYM).
    static var mainBinaryUUID: String? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let cmd = p.assumingMemoryBound(to: load_command.self).pointee
            if cmd.cmd == UInt32(LC_UUID) {
                let u = p.assumingMemoryBound(to: uuid_command.self).pointee.uuid
                return UUID(uuid: u).uuidString
            }
            p = p.advanced(by: Int(cmd.cmdsize))
        }
        return nil
    }
}
