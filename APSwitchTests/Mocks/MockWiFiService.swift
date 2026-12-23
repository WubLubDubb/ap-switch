import Foundation
@testable import APSwitch

/// 记录每次调用顺序与次数的假 Wi-Fi 服务，用于无断网全场景回归测试
final class MockWiFiService: WiFiService, @unchecked Sendable {
    enum CallEvent: Equatable {
        case readSnapshot
        case scan(ssidData: Data)
        case disassociate
        case associate(scanID: UUID, targetBSSID: String, security: WiFiSecurityKind)
    }

    private let lock = NSLock()

    /// 每次 readCurrentSnapshot 依次出队；队列为空时重复最后一个快照
    var snapshotQueue: [ConnectionSnapshot] = []
    /// 每次 scanForNetworks 依次出队结果
    var scanResultQueue: [Result<ScanBatch, Error>] = []
    /// disassociate 行为配置
    var disassociateError: Error?
    var disassociateDelay: Duration?
    /// associate 行为配置
    var associateError: Error?
    var associateDelay: Duration?
    /// 自定义钩子：在某次操作时修改外部状态（例如模拟权限在断开后被撤回）
    var onDisassociate: (@Sendable () -> Void)?
    var onScan: (@Sendable (Int) -> Void)?

    private var events: [CallEvent] = []
    private var lastSnapshot: ConnectionSnapshot?
    private var validScanIDsAfterDisassociate: Set<UUID> = []
    private var scanInvocationCount = 0

    var callEvents: [CallEvent] {
        lock.withLock { events }
    }

    var disassociateCount: Int {
        lock.withLock {
            events.filter {
                if case .disassociate = $0 { return true }
                return false
            }.count
        }
    }

    var associateCount: Int {
        lock.withLock {
            events.filter {
                if case .associate = $0 { return true }
                return false
            }.count
        }
    }

    var scanCount: Int {
        lock.withLock {
            events.filter {
                if case .scan = $0 { return true }
                return false
            }.count
        }
    }

    func readCurrentSnapshot(authorization: LocationAuthorizationState) async -> ConnectionSnapshot {
        let next: ConnectionSnapshot = lock.withLock {
            events.append(.readSnapshot)
            if !snapshotQueue.isEmpty {
                let item = snapshotQueue.removeFirst()
                lastSnapshot = item
                return item
            }
            if let lastSnapshot {
                return lastSnapshot
            }
            return ConnectionSnapshot(
                interfaceName: "en0",
                isPowerOn: true,
                ssidData: nil,
                ssidDisplayName: nil,
                bssid: nil,
                channel: nil,
                band: .unknown,
                rssi: nil,
                security: .unknown,
                readability: .disconnected
            )
        }
        return next
    }

    func scanForNetworks(
        ssidData: Data,
        authorization: LocationAuthorizationState
    ) async throws -> ScanBatch {
        let (result, count, hook): (Result<ScanBatch, Error>, Int, (@Sendable (Int) -> Void)?) = lock.withLock {
            events.append(.scan(ssidData: ssidData))
            scanInvocationCount += 1
            let res: Result<ScanBatch, Error>
            if !scanResultQueue.isEmpty {
                res = scanResultQueue.removeFirst()
            } else {
                res = .success(ScanBatch(ssidData: ssidData, candidates: []))
            }
            if case .success(let batch) = res {
                validScanIDsAfterDisassociate.insert(batch.scanID)
            }
            return (res, scanInvocationCount, onScan)
        }
        hook?(count)
        return try result.get()
    }

    func disassociate() async throws {
        let (delay, err, hook): (Duration?, Error?, (@Sendable () -> Void)?) = lock.withLock {
            events.append(.disassociate)
            // 与真实 CoreWLANService 一致：断开时清空所有旧扫描批次
            validScanIDsAfterDisassociate.removeAll()
            return (disassociateDelay, disassociateError, onDisassociate)
        }
        if let delay {
            try? await Task.sleep(for: delay)
        }
        hook?()
        if let err {
            throw err
        }
    }

    func associate(
        scanID: UUID,
        targetBSSID: String,
        expectedSSIDData: Data,
        expectedSecurity: WiFiSecurityKind,
        password: String
    ) async throws {
        let (isFresh, delay, err): (Bool, Duration?, Error?) = lock.withLock {
            let normalized = BSSIDFormatter.normalize(targetBSSID)
            events.append(.associate(scanID: scanID, targetBSSID: normalized, security: expectedSecurity))
            let fresh = validScanIDsAfterDisassociate.contains(scanID)
            return (fresh, associateDelay, associateError)
        }
        guard isFresh else {
            throw WiFiServiceError.staleScanCache
        }
        if let delay {
            try? await Task.sleep(for: delay)
        }
        if let err {
            throw err
        }
    }
}
