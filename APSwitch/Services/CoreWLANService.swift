import CoreWLAN
import Foundation

/// 基于 CoreWLAN 的真实 Wi-Fi 服务实现
/// 所有同步扫描、解除关联与连接调用均隔离在专用串行队列中，避免阻塞主线程且不泄露可变框架对象
public final class CoreWLANService: WiFiService, @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.apswitch.corewlan.serial", qos: .userInitiated)
    private let client: CWWiFiClient

    /// 仅保存最近一次扫描的原始 CWNetwork 缓存，disassociate 时立即清空
    private var latestScanID: UUID?
    private var latestNetworksByBSSID: [String: CWNetwork] = [:]

    public init(client: CWWiFiClient = .shared()) {
        self.client = client
    }

    public func readCurrentSnapshot(authorization: LocationAuthorizationState) async -> ConnectionSnapshot {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: ConnectionSnapshot(
                        interfaceName: nil,
                        isPowerOn: false,
                        ssidData: nil,
                        ssidDisplayName: nil,
                        bssid: nil,
                        channel: nil,
                        band: .unknown,
                        rssi: nil,
                        security: .unknown,
                        readability: .noInterface
                    ))
                    return
                }
                let snapshot = self.buildSnapshotSync(authorization: authorization)
                continuation.resume(returning: snapshot)
            }
        }
    }

    public func scanForNetworks(
        ssidData: Data,
        authorization: LocationAuthorizationState
    ) async throws -> ScanBatch {
        guard authorization.isAuthorized else {
            throw WiFiServiceError.locationPermissionDenied
        }

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                guard let interface = self.resolveInterfaceSync() else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                guard interface.powerOn() else {
                    continuation.resume(throwing: WiFiServiceError.powerOff)
                    return
                }

                do {
                    let networks = try interface.scanForNetworks(withSSID: ssidData)
                    let scanID = UUID()
                    var cachedByBSSID: [String: CWNetwork] = [:]
                    var candidates: [AccessPointCandidate] = []

                    for network in networks {
                        guard let rawBSSID = network.bssid, !rawBSSID.isEmpty else { continue }
                        guard let netSSIDData = network.ssidData, netSSIDData == ssidData else { continue }
                        let normalizedBSSID = BSSIDFormatter.normalize(rawBSSID)

                        // 若同一 BSSID 在单次扫描中出现多条，保留信号较强或信息更全的一条
                        if let existing = cachedByBSSID[normalizedBSSID],
                           existing.rssiValue >= network.rssiValue {
                            continue
                        }
                        cachedByBSSID[normalizedBSSID] = network

                        let supported = Self.detectSupportedSecurities(for: network)
                        let primary = Self.choosePrimarySecurity(from: supported)
                        let displayName = network.ssid
                            ?? String(data: netSSIDData, encoding: .utf8)
                            ?? "未命名网络"

                        let candidate = AccessPointCandidate(
                            bssid: normalizedBSSID,
                            ssidData: netSSIDData,
                            ssidDisplayName: displayName,
                            channel: network.wlanChannel?.channelNumber,
                            band: Self.mapBand(network.wlanChannel?.channelBand),
                            rssi: network.rssiValue,
                            supportedSecurities: supported,
                            primarySecurity: primary
                        )
                        candidates.removeAll { $0.bssid == normalizedBSSID }
                        candidates.append(candidate)
                    }

                    self.latestScanID = scanID
                    self.latestNetworksByBSSID = cachedByBSSID

                    let batch = ScanBatch(
                        scanID: scanID,
                        ssidData: ssidData,
                        candidates: candidates,
                        scannedAt: Date()
                    )
                    continuation.resume(returning: batch)
                } catch {
                    let opErr = SwitchOperationError(stage: "扫描同名接入点", error: error)
                    continuation.resume(throwing: WiFiServiceError.underlying(opErr))
                }
            }
        }
    }

    public func disassociate() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                // 断开前先强制清空旧扫描缓存，彻底杜绝复用旧 CWNetwork 对象
                self.latestScanID = nil
                self.latestNetworksByBSSID.removeAll()

                guard let interface = self.resolveInterfaceSync() else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                guard interface.powerOn() else {
                    continuation.resume(throwing: WiFiServiceError.powerOff)
                    return
                }

                interface.disassociate()
                continuation.resume(returning: ())
            }
        }
    }

    public func associate(
        scanID: UUID,
        targetBSSID: String,
        expectedSSIDData: Data,
        expectedSecurity: WiFiSecurityKind,
        password: String
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                // 校验扫描批次必须是最新的，防止使用过时缓存
                guard self.latestScanID == scanID else {
                    continuation.resume(throwing: WiFiServiceError.staleScanCache)
                    return
                }
                let normalizedTarget = BSSIDFormatter.normalize(targetBSSID)
                guard let network = self.latestNetworksByBSSID[normalizedTarget] else {
                    continuation.resume(throwing: WiFiServiceError.targetNotFoundInScan)
                    return
                }
                // 使用完毕后立即清除扫描缓存引用
                defer {
                    self.latestScanID = nil
                    self.latestNetworksByBSSID.removeAll()
                }

                guard let interface = self.resolveInterfaceSync() else {
                    continuation.resume(throwing: WiFiServiceError.noInterface)
                    return
                }
                guard interface.powerOn() else {
                    continuation.resume(throwing: WiFiServiceError.powerOff)
                    return
                }

                // 再次校验目标对象的原始 SSID Data 与安全类型，防止安全降级
                guard network.ssidData == expectedSSIDData,
                      let cwSecurity = Self.mapToCWSecurity(expectedSecurity),
                      network.supportsSecurity(cwSecurity) else {
                    continuation.resume(throwing: WiFiServiceError.securityMismatch)
                    return
                }

                do {
                    try interface.associate(to: network, password: password)
                    continuation.resume(returning: ())
                } catch {
                    let opErr = SwitchOperationError(stage: "关联目标接入点", error: error)
                    continuation.resume(throwing: WiFiServiceError.underlying(opErr))
                }
            }
        }
    }

    // MARK: - 内部同步辅助方法（仅在串行队列内调用）

    private func resolveInterfaceSync() -> CWInterface? {
        if let primary = client.interface() {
            return primary
        }
        return client.interfaces()?.first
    }

    private func buildSnapshotSync(authorization: LocationAuthorizationState) -> ConnectionSnapshot {
        let now = Date()
        guard let interface = resolveInterfaceSync() else {
            return ConnectionSnapshot(
                interfaceName: nil,
                isPowerOn: false,
                ssidData: nil,
                ssidDisplayName: nil,
                bssid: nil,
                channel: nil,
                band: .unknown,
                rssi: nil,
                security: .unknown,
                timestamp: now,
                readability: .noInterface
            )
        }

        let name = interface.interfaceName
        let powerOn = interface.powerOn()
        guard powerOn else {
            return ConnectionSnapshot(
                interfaceName: name,
                isPowerOn: false,
                ssidData: nil,
                ssidDisplayName: nil,
                bssid: nil,
                channel: nil,
                band: .unknown,
                rssi: nil,
                security: .unknown,
                timestamp: now,
                readability: .powerOff
            )
        }

        // 未授予定位权限时，不能把空 BSSID/SSID 误判为断网
        guard authorization.isAuthorized else {
            return ConnectionSnapshot(
                interfaceName: name,
                isPowerOn: true,
                ssidData: nil,
                ssidDisplayName: nil,
                bssid: nil,
                channel: interface.wlanChannel()?.channelNumber,
                band: Self.mapBand(interface.wlanChannel()?.channelBand),
                rssi: interface.serviceActive() ? interface.rssiValue() : nil,
                security: Self.mapSecurity(interface.security()),
                timestamp: now,
                readability: .locationPermissionRequired(authorization)
            )
        }

        let ssidData = interface.ssidData()
        let rawBSSID = interface.bssid()
        let channelObj = interface.wlanChannel()
        let security = Self.mapSecurity(interface.security())

        if let ssidData, let rawBSSID, !rawBSSID.isEmpty {
            let ssidName = interface.ssid()
                ?? String(data: ssidData, encoding: .utf8)
                ?? "未命名网络"
            return ConnectionSnapshot(
                interfaceName: name,
                isPowerOn: true,
                ssidData: ssidData,
                ssidDisplayName: ssidName,
                bssid: rawBSSID,
                channel: channelObj?.channelNumber,
                band: Self.mapBand(channelObj?.channelBand),
                rssi: interface.rssiValue(),
                security: security,
                timestamp: now,
                readability: .connected
            )
        }

        // 已授予定位权限且 Wi-Fi 电源开启时：
        // - SSID Data 与 BSSID 均为空，判定为已离线（注：macOS 下 disassociate 后 serviceActive() 仍为 true，不可据此误判）
        // - 仅读到其中一项而另一项为空，判定为标识暂不可读
        let hasSSID = (ssidData != nil)
        let hasBSSID = (rawBSSID != nil && !(rawBSSID?.isEmpty ?? true))
        if hasSSID || hasBSSID {
            let ssidName = interface.ssid()
                ?? ssidData.flatMap { String(data: $0, encoding: .utf8) }
            return ConnectionSnapshot(
                interfaceName: name,
                isPowerOn: true,
                ssidData: ssidData,
                ssidDisplayName: ssidName,
                bssid: rawBSSID,
                channel: channelObj?.channelNumber,
                band: Self.mapBand(channelObj?.channelBand),
                rssi: interface.rssiValue(),
                security: security,
                timestamp: now,
                readability: .identifierUnavailable
            )
        }

        return ConnectionSnapshot(
            interfaceName: name,
            isPowerOn: true,
            ssidData: nil,
            ssidDisplayName: nil,
            bssid: nil,
            channel: nil,
            band: .unknown,
            rssi: nil,
            security: .unknown,
            timestamp: now,
            readability: .disconnected
        )
    }

    // MARK: - CoreWLAN 枚举映射

    private static func mapBand(_ band: CWChannelBand?) -> WiFiBand {
        guard let band else { return .unknown }
        switch band {
        case .band2GHz:
            return .band2GHz
        case .band5GHz:
            return .band5GHz
        case .band6GHz:
            return .band6GHz
        case .bandUnknown:
            return .unknown
        @unknown default:
            return .unknown
        }
    }

    private static func mapSecurity(_ security: CWSecurity) -> WiFiSecurityKind {
        switch security {
        case .none:
            return .none
        case .WEP:
            return .wep
        case .wpaPersonal:
            return .wpaPersonal
        case .wpaPersonalMixed:
            return .wpaPersonalMixed
        case .wpa2Personal:
            return .wpa2Personal
        case .wpa3Personal:
            return .wpa3Personal
        case .wpa3Transition:
            return .wpa3Transition
        case .personal:
            return .wpaPersonalMixed
        case .wpaEnterprise, .wpaEnterpriseMixed, .wpa2Enterprise, .wpa3Enterprise, .enterprise, .dynamicWEP:
            return .enterprise
        case .OWE, .oweTransition:
            return .none
        case .unknown:
            return .unknown
        @unknown default:
            return .unknown
        }
    }

    private static func mapToCWSecurity(_ kind: WiFiSecurityKind) -> CWSecurity? {
        switch kind {
        case .none:
            return CWSecurity.none
        case .wep:
            return .WEP
        case .wpaPersonal:
            return .wpaPersonal
        case .wpaPersonalMixed:
            return .wpaPersonalMixed
        case .wpa2Personal:
            return .wpa2Personal
        case .wpa3Personal:
            return .wpa3Personal
        case .wpa3Transition:
            return .wpa3Transition
        case .enterprise, .unknown:
            return nil
        }
    }

    private static func detectSupportedSecurities(for network: CWNetwork) -> Set<WiFiSecurityKind> {
        let checks: [(CWSecurity, WiFiSecurityKind)] = [
            (.wpa3Personal, .wpa3Personal),
            (.wpa3Transition, .wpa3Transition),
            (.wpa2Personal, .wpa2Personal),
            (.wpaPersonalMixed, .wpaPersonalMixed),
            (.wpaPersonal, .wpaPersonal),
            (.wpa3Enterprise, .enterprise),
            (.wpa2Enterprise, .enterprise),
            (.wpaEnterpriseMixed, .enterprise),
            (.wpaEnterprise, .enterprise),
            (.enterprise, .enterprise),
            (.WEP, .wep),
            (.none, .none)
        ]
        var result: Set<WiFiSecurityKind> = []
        for (cw, kind) in checks {
            if network.supportsSecurity(cw) {
                result.insert(kind)
            }
        }
        return result
    }

    private static func choosePrimarySecurity(from set: Set<WiFiSecurityKind>) -> WiFiSecurityKind {
        let priority: [WiFiSecurityKind] = [
            .wpa3Personal,
            .wpa3Transition,
            .wpa2Personal,
            .wpaPersonalMixed,
            .wpaPersonal,
            .enterprise,
            .wep,
            .none
        ]
        for item in priority where set.contains(item) {
            return item
        }
        return .unknown
    }
}
