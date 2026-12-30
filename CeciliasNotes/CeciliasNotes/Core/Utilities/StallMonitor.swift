#if DEBUG
import Foundation

/// Test aid: `-CNStallLog <path>` appends a line each time the main
/// thread is unable to run anything for more than 100 ms.
enum StallMonitor {
    static func startIfRequested() {
        guard let path = UserDefaults.standard.string(forKey: "CNStallLog") else { return }
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let log = FileHandle(forWritingAtPath: path) else { return }
        let started = Date()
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
