import Foundation

// One clock per serial sender. Use a one-shot timer only when a fresh frame or
// pointer position is waiting for its slot. No periodic wakeups while idle.
final class PreviewClock {
    static let rates = 60...90
    static let period = 1.0 / Double(rates.upperBound)
    private let wake = DispatchSemaphore(value:0)
    private let timer = DispatchSource.makeTimerSource(flags:.strict, queue:.global(qos:.userInteractive))

    init() {
        timer.setEventHandler { [wake] in wake.signal() }
        timer.activate()
    }

    deinit { timer.cancel() }

    func wait(until deadline: TimeInterval) {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            let due = DispatchTime.now() + remaining
            timer.schedule(deadline:due, leeway:.nanoseconds(0))
            // Still make progress if the timer's queue is saturated. An early
            // or late signal cannot advance the next slot past its own check.
            _ = wake.wait(timeout:due + .milliseconds(2))
        }
    }
}
