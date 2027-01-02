#if DEBUG
import Foundation
#if os(iOS)
import UIKit
#endif

/// Test aid: `-CNStallLog <path>` appends a line each time the main
/// thread is unable to run anything for more than 100 ms.
enum StallMonitor {
    static func startIfRequested() {
        guard let path = UserDefaults.standard.string(forKey: "CNStallLog") else { return }
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let log = FileHandle(forWritingAtPath: path) else { return }
        let started = Date()
        #if os(iOS)
        // Proof for the chaos tests that the app got the low-memory warnings.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in log.write(Data("{\"memoryWarning\":true}\n".utf8)) }
        // `simctl spawn <device> notifyutil -p app.ceciliasnotes.test.memory`
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async { _ = UIApplication.shared.perform(Selector(("_performMemoryWarning"))) }
            },
            "app.ceciliasnotes.test.memory" as CFString, nil, .deliverImmediately
        )
        #endif
        Thread.detachNewThread {
            while true {
                let sent = Date()
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let ms = Int(Date().timeIntervalSince(sent) * 1000)
                if ms > 100 {
                    let at = String(format: "%.1f", sent.timeIntervalSince(started))
                    log.write(Data("{\"at\":\(at),\"ms\":\(ms)}\n".utf8))
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }
}
#endif
