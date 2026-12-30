import Foundation

/// Keeps the app responsive during long work that has to stay on the
/// main thread (SwiftData rows, UIKit drawing). Call `breathe()` between
/// small steps: once a frame's worth of time is used up, it lets the app
/// handle touches and redraw before the next step.
@MainActor
final class WorkPacer {
    private var last = ContinuousClock.now

    func breathe() async {
        guard ContinuousClock.now - last > .milliseconds(30) else { return }
        do {
            // A real sleep, not `Task.yield()`: it guarantees a trip
            // through the run loop.
            try await Task.sleep(for: .milliseconds(1))
        } catch {
            await Task.yield()   // cancelled: the caller decides when to stop
        }
        last = .now
    }
}

/// Hands a value that isn't `Sendable` (PDFKit objects) to another thread.
/// Only for values that a single task uses at a time.
nonisolated struct Handoff<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
