import Foundation

/// 一次扫描的不可变结果封装，包含唯一扫描批次 ID 以防止断开后误用旧缓存
public struct ScanBatch: Sendable, Equatable {
    public let scanID: UUID
    public let ssidData: Data
    public let candidates: [AccessPointCandidate]
    public let scannedAt: Date

    public init(
        scanID: UUID = UUID(),
        ssidData: Data,
        candidates: [AccessPointCandidate],
        scannedAt: Date = Date()
    ) {
        self.scanID = scanID
        self.ssidData = ssidData
        self.candidates = candidates
        self.scannedAt = scannedAt
    }
}

/// Wi-Fi 服务层的错误类型
public enum WiFiServiceError: LocalizedError, Sendable {
    case noInterface
    case powerOff
    case locationPermissionDenied
    case staleScanCache
    case targetNotFoundInScan
    case securityMismatch
    case underlying(SwitchOperationError)

    public var errorDescription: String? {
        switch self {
        case .noInterface:
            return "未检测到可用的 Wi-Fi 接口。"
        case .powerOff:
            return "Wi-Fi 当前已关闭。"
        case .locationPermissionDenied:
            return "未授予定位权限，无法读取接入点标识。"
        case .staleScanCache:
            return "扫描结果已失效，禁止复用断开前的缓存对象。"
        case .targetNotFoundInScan:
            return "最新扫描结果中未找到目标接入点。"
        case .securityMismatch:
            return "目标接入点的安全类型与当前网络不匹配，已阻止降级连接。"
        case .underlying(let opErr):
            return "系统接口错误（\(opErr.domain) #\(opErr.code)）：\(opErr.localizedDescription)"
        }
    }
}

/// 抽象的 Wi-Fi 服务协议，真实环境由 CoreWLANService 实现，单元测试由假服务替换
public protocol WiFiService: Sendable {
    /// 读取当前不可变连接快照
    func readCurrentSnapshot(authorization: LocationAuthorizationState) async -> ConnectionSnapshot

    /// 按原始 SSID 字节扫描同名接入点
    func scanForNetworks(
        ssidData: Data,
        authorization: LocationAuthorizationState
    ) async throws -> ScanBatch

    /// 解除当前 Wi-Fi 关联（保持无线网卡开启），并立即清空旧扫描缓存
    func disassociate() async throws

    /// 使用指定批次的最新扫描结果发起单次定向关联
    /// 密码仅在调用栈内短暂使用，调用层与实现层均不持久保存
    func associate(
        scanID: UUID,
        targetBSSID: String,
        expectedSSIDData: Data,
        expectedSecurity: WiFiSecurityKind,
        password: String
    ) async throws
}
