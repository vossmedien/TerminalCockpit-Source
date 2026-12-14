import Foundation

@MainActor
public final class MainThreadHangMonitor {
    private let intervalMilliseconds = 10.0
    private var lastTick = DispatchTime.now().uptimeNanoseconds
    private var running = false

    public private(set) var maximumDelayMilliseconds = 0.0
    public private(set) var delaysOver100Milliseconds = 0

    public init() {}

    public func start() {
        guard !running else { return }
        running = true
        lastTick = DispatchTime.now().uptimeNanoseconds
        scheduleTick()
    }

    public func stop() {
        running = false
    }

    private func scheduleTick() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard running else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Double(now - lastTick) / 1_000_000
        let delay = max(0, elapsed - intervalMilliseconds)
        maximumDelayMilliseconds = max(maximumDelayMilliseconds, delay)
        if delay > 100 {
            delaysOver100Milliseconds += 1
        }
        lastTick = now
        scheduleTick()
    }
}
