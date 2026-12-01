import Foundation

/// Wall-clock time and waiting. Core reads the time and sleeps only through this. Inside this
/// module it shadows the standard library's `Clock`.
public protocol Clock: Sendable {
    func now() -> Date
    func sleep(seconds: Double)
}

public struct SystemClock: Clock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(seconds: Double) {
        guard seconds > 0 else { return }
        Thread.sleep(forTimeInterval: seconds)
    }
}
