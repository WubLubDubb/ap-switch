import Foundation

/// 网络健康状态分级
public enum NetworkHealthStatus: String, Sendable, Equatable {
    /// 未开启监控或尚未完成首次采样
    case unknown
    /// 网关、DNS 与公网探测全部正常
    case healthy
    /// 检测到网关不可达、高延迟、DNS 或公网探测异常（菜单栏图标变红）
    case abnormal
}

/// 单项异常告警标识
public enum NetworkAlertKind: String, Sendable, Equatable, Hashable {
    case gatewayUnreachable
    case gatewayHighLatency
    case wifiDNSFailed
    case appleProbeFailed
    case baiduProbeFailed

    public var displayName: String {
        switch self {
        case .gatewayUnreachable:
            return "网关超时"
        case .gatewayHighLatency:
            return "网关高延迟"
        case .wifiDNSFailed:
            return "DNS 异常"
        case .appleProbeFailed:
            return "苹果不可达"
        case .baiduProbeFailed:
            return "百度不可达"
        }
    }
}

/// 一次网络健康探测的不可变快照（不含任何个人隐私或内网敏感配置）
public struct NetworkHealthSnapshot: Sendable, Equatable {
    public let status: NetworkHealthStatus
    public let gatewayLatencyMs: Double?
    public let appleStatusCode: Int?
    public let baiduStatusCode: Int?
    public let dnsResolved: Bool?
    public let alerts: [NetworkAlertKind]
    public let checkedAt: Date

    public init(
        status: NetworkHealthStatus,
        gatewayLatencyMs: Double? = nil,
        appleStatusCode: Int? = nil,
        baiduStatusCode: Int? = nil,
        dnsResolved: Bool? = nil,
        alerts: [NetworkAlertKind] = [],
        checkedAt: Date = Date()
    ) {
        self.status = status
        self.gatewayLatencyMs = gatewayLatencyMs
        self.appleStatusCode = appleStatusCode
        self.baiduStatusCode = baiduStatusCode
        self.dnsResolved = dnsResolved
        self.alerts = alerts
        self.checkedAt = checkedAt
    }

    public static let unknown = NetworkHealthSnapshot(status: .unknown)

    /// 根据各单项探测结果统一计算异常列表与整体状态
    public static func evaluate(
        gatewayLatencyMs: Double?,
        hasGatewayIP: Bool,
        dnsResolved: Bool?,
        appleStatusCode: Int?,
        baiduStatusCode: Int?,
        highLatencyThresholdMs: Double = 300.0,
        checkedAt: Date = Date()
    ) -> NetworkHealthSnapshot {
        var alerts: [NetworkAlertKind] = []

        if hasGatewayIP {
            if let latency = gatewayLatencyMs {
                if latency >= highLatencyThresholdMs {
                    alerts.append(.gatewayHighLatency)
                }
            } else {
                alerts.append(.gatewayUnreachable)
            }
        }

        if dnsResolved == false {
            alerts.append(.wifiDNSFailed)
        }

        if let code = appleStatusCode {
            if code == 0 {
                alerts.append(.appleProbeFailed)
            }
        } else {
            alerts.append(.appleProbeFailed)
        }

        if let code = baiduStatusCode {
            if code == 0 {
                alerts.append(.baiduProbeFailed)
            }
        } else {
            alerts.append(.baiduProbeFailed)
        }

        let status: NetworkHealthStatus = alerts.isEmpty ? .healthy : .abnormal
        return NetworkHealthSnapshot(
            status: status,
            gatewayLatencyMs: gatewayLatencyMs,
            appleStatusCode: appleStatusCode,
            baiduStatusCode: baiduStatusCode,
            dnsResolved: dnsResolved,
            alerts: alerts,
            checkedAt: checkedAt
        )
    }

    /// 面板内展示的精简摘要
    public var summaryText: String {
        switch status {
        case .unknown:
            return "等待网络健康检测…"
        case .healthy:
            let gwText = gatewayLatencyMs.map { String(format: "网关 %.0f ms", $0) } ?? "网关 -"
            let appleText = appleStatusCode.map { "苹果 \($0)" } ?? "苹果 -"
            let baiduText = baiduStatusCode.map { "百度 \($0)" } ?? "百度 -"
            return "网络正常 · \(gwText) · \(appleText) · \(baiduText)"
        case .abnormal:
            let reason = alerts.map(\.displayName).joined(separator: "、")
            if let gw = gatewayLatencyMs {
                return "网络异常（\(reason)）· 网关 \(String(format: "%.0f", gw)) ms"
            }
            return "网络异常（\(reason)）"
        }
    }
}
