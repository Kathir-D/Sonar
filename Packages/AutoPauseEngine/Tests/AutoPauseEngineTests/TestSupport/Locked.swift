import Foundation

/// A value that more than one thread reads and writes.
///
/// Test hooks run on the adapter or engine queue while the test thread reads
/// the same state. A plain `var` there is a data race, so use this instead.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) { _value = value }

    var value: Value {
        get { withLock { $0 } }
        set { withLock { $0 = newValue } }
    }

    @discardableResult
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&_value)
    }
}

extension Locked where Value == Bool {
    /// Sets the flag. Returns true only for the first caller.
    func setOnce() -> Bool {
        withLock { flag in
            defer { flag = true }
            return !flag
        }
    }
}
