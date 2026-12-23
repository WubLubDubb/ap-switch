import Foundation
@testable import APSwitch

/// 测试用假时钟，默认立即返回以加速轮询测试，同时支持按需模拟挂起以触发超时
final class MockClock: SwitchClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date
    private var sleepLog: [Duration] = []
    /// 默认不触发底层调用超时；在专门测试卡死超时的用例中开启为 true
    var realSleepForTimeoutDurations: Bool = false

    init(startDate: Date = Date(timeIntervalSince1970: 1_766_462_319)) {
        self.currentDate = startDate
    }

    func now() -> Date {
        lock.withLock { currentDate }
    }

    var recordedSleeps: [Duration] {
        lock.withLock { sleepLog }
    }

    func sleep(for duration: Duration) async throws {
        lock.withLock {
            sleepLog.append(duration)
            let seconds = Double(duration.components.seconds)
                + Double(duration.components.attoseconds) / 1e18
            currentDate = currentDate.addingTimeInterval(seconds)
        }
        await Task.yield()
    }

    func sleepForCallTimeout(for duration: Duration) async throws {
        if realSleepForTimeoutDurations {
            try await Task.sleep(for: duration)
        } else {
            // 默认挂起直到被正常取消，避免普通快速单元测试误触发超时
            try await Task.sleep(for: .seconds(3600))
        }
    }
}
