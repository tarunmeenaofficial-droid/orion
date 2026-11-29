import Foundation
import UIKit

/// Remembers whether the app was streaming and how much memory it used, so the next launch can
/// tell an iOS kill (memory, watchdog) from a normal exit and log it for diagnosis.
enum RunHealth {
    private static let key = "run.health"

    static func mark(streaming: Bool, memoryMB: Int = 0) {
        UserDefaults.standard.set(["streaming": streaming, "mem": memoryMB, "at": Date().timeIntervalSince1970], forKey: key)
    }

    /// Call once at launch.
    static func reportPreviousRun() {
        if let d = UserDefaults.standard.dictionary(forKey: key), d["streaming"] as? Bool == true {
            let mem = d["mem"] as? Int ?? 0
            let ago = Int(Date().timeIntervalSince1970 - (d["at"] as? Double ?? 0))
            Log.error("previous run ended unexpectedly while streaming (last memory \(mem) MB, \(ago) s before this launch)")
        }
        mark(streaming: false)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            Log.warn("iOS memory warning (footprint \(footprintMB()) MB)")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            mark(streaming: false)
        }
    }

    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}
