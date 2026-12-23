import Foundation

/// 定位权限状态，用于决定 CoreWLAN 是否可读取 SSID 与 BSSID
public enum LocationAuthorizationState: String, Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted

    /// 是否已具备读取 Wi-Fi 接入点标识的授权
    public var isAuthorized: Bool {
        self == .authorized
    }

    /// 面向用户的状态说明
    public var localizedDescription: String {
        switch self {
        case .notDetermined:
            return "尚未授予定位权限"
        case .authorized:
            return "已授予定位权限"
        case .denied:
            return "定位权限已拒绝"
        case .restricted:
            return "定位权限受系统限制"
        }
    }
}

/// 无线频段
public enum WiFiBand: String, Sendable, Equatable, Hashable {
    case band2GHz
    case band5GHz
    case band6GHz
    case unknown

    /// 面向界面的频段标签
    public var displayName: String {
        switch self {
        case .band2GHz:
            return "2.4 GHz"
        case .band5GHz:
            return "5 GHz"
        case .band6GHz:
            return "6 GHz"
        case .unknown:
            return "未知频段"
        }
    }
}

/// Wi-Fi 安全类型抽象，严格区分个人密码型、企业型与开放型，防止安全降级
public enum WiFiSecurityKind: String, Sendable, Equatable, Hashable {
    case none
    case wep
    case wpaPersonal
    case wpaPersonalMixed
    case wpa2Personal
    case wpa3Personal
    case wpa3Transition
    case enterprise
    case unknown

    /// 首版是否支持主动切换
    /// 优先开放已实机验证的个人密码型混合模式与常见 WPA2/WPA3 个人密码模式
    public var isSupportedForManualSwitch: Bool {
        switch self {
        case .wpaPersonalMixed, .wpa2Personal, .wpa3Personal, .wpa3Transition, .wpaPersonal:
            return true
        case .none, .wep, .enterprise, .unknown:
            return false
        }
    }

    /// 面向用户的安全类型名称
    public var displayName: String {
        switch self {
        case .none:
            return "开放网络"
        case .wep:
            return "WEP"
        case .wpaPersonal:
            return "WPA 个人"
        case .wpaPersonalMixed:
            return "WPA/WPA2 个人"
        case .wpa2Personal:
            return "WPA2 个人"
        case .wpa3Personal:
            return "WPA3 个人"
        case .wpa3Transition:
            return "WPA2/WPA3 个人"
        case .enterprise:
            return "企业级 802.1X"
        case .unknown:
            return "未知安全类型"
        }
    }

    /// 当不支持切换时的中文原因说明
    public var unsupportedSwitchReason: String? {
        switch self {
        case .wpaPersonalMixed, .wpa2Personal, .wpa3Personal, .wpa3Transition, .wpaPersonal:
            return nil
        case .enterprise:
            return "当前为企业级 802.1X 网络，首版仅提供只读信息，不支持手动切换。"
        case .none:
            return "当前为开放网络，首版仅提供只读信息，不支持手动切换。"
        case .wep:
            return "当前为旧版 WEP 网络，首版仅提供只读信息，不支持手动切换。"
        case .unknown:
            return "无法确认当前网络的安全类型，为避免安全降级，首版暂不支持切换。"
        }
    }
}

/// 当前连接的可读状态分类
public enum ConnectionReadability: Sendable, Equatable {
    /// 正常已连接且 BSSID 与 SSID 均可读
    case connected
    /// 未检测到可用的 Wi-Fi 硬件接口
    case noInterface
    /// Wi-Fi 电源已关闭
    case powerOff
    /// 未连接到任何 Wi-Fi 网络
    case disconnected
    /// 未授予定位权限，无法读取 BSSID
    case locationPermissionRequired(LocationAuthorizationState)
    /// 已开启接口并可能已连接，但系统隐藏了 BSSID/SSID 或状态未知
    case identifierUnavailable
}

/// 不可变的当前 Wi-Fi 连接快照（绝不包含密码）
public struct ConnectionSnapshot: Sendable, Equatable {
    public let interfaceName: String?
    public let isPowerOn: Bool
    public let ssidData: Data?
    public let ssidDisplayName: String?
    /// 规范化后的完整小写 BSSID（例如 "02:00:00:00:01:b0"）
    public let bssid: String?
    public let channel: Int?
    public let band: WiFiBand
    public let rssi: Int?
    public let security: WiFiSecurityKind
    public let timestamp: Date
    public let readability: ConnectionReadability

    public init(
        interfaceName: String?,
        isPowerOn: Bool,
        ssidData: Data?,
        ssidDisplayName: String?,
        bssid: String?,
        channel: Int?,
        band: WiFiBand,
        rssi: Int?,
        security: WiFiSecurityKind,
        timestamp: Date = Date(),
        readability: ConnectionReadability
    ) {
        self.interfaceName = interfaceName
        self.isPowerOn = isPowerOn
        self.ssidData = ssidData
        self.ssidDisplayName = ssidDisplayName
        self.bssid = bssid.map(BSSIDFormatter.normalize)
        self.channel = channel
        self.band = band
        self.rssi = rssi
        self.security = security
        self.timestamp = timestamp
        self.readability = readability
    }

    /// 是否确认处于有效已连接且标识完整可读的状态
    public var isFullyReadableConnected: Bool {
        readability == .connected && isPowerOn && ssidData != nil && bssid != nil
    }

    /// 是否明确确认已断开（电源开启、有权限、无 SSID 且无 BSSID）
    public var isConfirmedDisconnected: Bool {
        readability == .disconnected && isPowerOn && ssidData == nil && bssid == nil
    }
}

/// 同名网络下的单个接入点候选（不可变值类型）
public struct AccessPointCandidate: Sendable, Equatable, Identifiable {
    /// 使用规范化后的完整 BSSID 作为唯一标识
    public var id: String { bssid }
    public let bssid: String
    public let ssidData: Data
    public let ssidDisplayName: String
    public let channel: Int?
    public let band: WiFiBand
    public let rssi: Int
    /// 该候选支持的全部安全类型集合
    public let supportedSecurities: Set<WiFiSecurityKind>
    /// 列表展示用的安全类型摘要
    public let primarySecurity: WiFiSecurityKind

    public init(
        bssid: String,
        ssidData: Data,
        ssidDisplayName: String,
        channel: Int?,
        band: WiFiBand,
        rssi: Int,
        supportedSecurities: Set<WiFiSecurityKind>,
        primarySecurity: WiFiSecurityKind
    ) {
        self.bssid = BSSIDFormatter.normalize(bssid)
        self.ssidData = ssidData
        self.ssidDisplayName = ssidDisplayName
        self.channel = channel
        self.band = band
        self.rssi = rssi
        self.supportedSecurities = supportedSecurities
        self.primarySecurity = primarySecurity
    }

    /// 判断候选是否兼容指定的源安全类型（防止安全降级）
    public func supports(security: WiFiSecurityKind) -> Bool {
        guard security != .unknown else { return false }
        return supportedSecurities.contains(security)
    }
}

/// BSSID 规范化与无歧义短标签生成工具
public enum BSSIDFormatter {
    /// 统一规范为小写、双位十六进制冒号分隔格式（如 "aa:bb:cc:dd:ee:0f"）
    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = trimmed.split(separator: ":")
        guard parts.count == 6 else { return trimmed }
        return parts.map { part in
            part.count == 1 ? "0\(part)" : String(part)
        }.joined(separator: ":")
    }

    /// 大写完整 BSSID 展示形式
    public static func fullDisplay(_ bssid: String) -> String {
        normalize(bssid).uppercased()
    }

    /// 为一组 BSSID 生成简洁且无重名歧义的短标签
    /// 默认显示末尾 2 段（如 "…:F6:B0"），若存在后缀冲突则自动向前扩展字节直到唯一
    public static func disambiguatedShortLabels(for bssids: [String]) -> [String: String] {
        let normalizedList = Array(Set(bssids.map(normalize)))
        var result: [String: String] = [:]

        // 按末尾 2 段先分组，如果同组多于 1 个则逐步扩展到 3、4、5、6 段
        for bssid in normalizedList {
            let octets = bssid.uppercased().split(separator: ":").map(String.init)
            guard octets.count == 6 else {
                result[bssid] = bssid.uppercased()
                continue
            }

            var chosenLabel = octets.joined(separator: ":")
            for tailLength in 2...6 {
                let suffix = octets.suffix(tailLength).joined(separator: ":")
                let hasCollision = normalizedList.contains { other in
                    guard other != bssid else { return false }
                    let otherOctets = other.uppercased().split(separator: ":").map(String.init)
                    guard otherOctets.count == 6 else { return false }
                    return otherOctets.suffix(tailLength).joined(separator: ":") == suffix
                }
                if !hasCollision {
                    chosenLabel = tailLength < 6 ? "…:\(suffix)" : suffix
                    break
                }
            }
            result[bssid] = chosenLabel
        }

        return result
    }
}
