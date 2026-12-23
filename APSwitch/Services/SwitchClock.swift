import Foundation

/// 可注入的时钟抽象，便于在单元测试中使用假时钟控制轮询与超时
public protocol SwitchClock: Sendable {
    func now() -> Date
    func sleep(for duration: Duration) async throws
    /// 用于底层调用超时监测的等待（真实实现与 sleep 一致，测试假时钟可按需控制是否触发超时）
    func sleepForCallTimeout(for duration: Duration) async throws
}

/// 真实系统时钟实现
public struct SystemSwitchClock: SwitchClock {
    public init() {}

    public func now() -> Date {
        Date()
    }

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    public func sleepForCallTimeout(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
