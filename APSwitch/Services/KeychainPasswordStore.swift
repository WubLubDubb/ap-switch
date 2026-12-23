import CryptoKit
import Foundation
import Security

/// 管理 APSwitch 专属的 macOS 钥匙串条目，用于按需记住当前 Wi-Fi 密码
/// 设计约束：
/// 1. 仅读写应用独立 Service，不访问系统网络钥匙串
/// 2. 账户标识同时绑定 SSID 原始字节哈希与安全类型，防止向同名不同安全类型的网络误提交密码
/// 3. 默认关闭保存，仅在用户主动勾选后写入，并提供随时删除入口
public protocol WiFiPasswordStoring: Sendable {
    func hasPassword(ssidData: Data, security: WiFiSecurityKind) -> Bool
    func loadPassword(ssidData: Data, security: WiFiSecurityKind) -> String?
    @discardableResult
    func savePassword(_ password: String, ssidData: Data, security: WiFiSecurityKind) -> Bool
    @discardableResult
    func deletePassword(ssidData: Data, security: WiFiSecurityKind) -> Bool
    @discardableResult
    func deleteAllPasswords() -> Bool
}

public struct KeychainPasswordStore: WiFiPasswordStoring {
    public static let serviceName = "local.apswitch.APSwitch.wifi-password"

    private let service: String

    public init(service: String = KeychainPasswordStore.serviceName) {
        self.service = service
    }

    /// 生成绑定原始 SSID 字节与安全类型的稳定账户标识（不暴露明文 SSID）
    public static func accountKey(ssidData: Data, security: WiFiSecurityKind) -> String {
        let digest = SHA256.hash(data: ssidData)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "ssid:\(hex)|sec:\(security.rawValue)"
    }

    public func hasPassword(ssidData: Data, security: WiFiSecurityKind) -> Bool {
        guard security.isSupportedForManualSwitch else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey(ssidData: ssidData, security: security),
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return status == errSecSuccess
    }

    public func loadPassword(ssidData: Data, security: WiFiSecurityKind) -> String? {
        guard security.isSupportedForManualSwitch else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey(ssidData: ssidData, security: security),
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public func savePassword(_ password: String, ssidData: Data, security: WiFiSecurityKind) -> Bool {
        guard security.isSupportedForManualSwitch, !password.isEmpty else { return false }
        guard let passwordData = password.data(using: .utf8) else { return false }

        let account = Self.accountKey(ssidData: ssidData, security: security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: passwordData
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = passwordData
            addQuery[kSecAttrLabel as String] = "APSwitch Wi-Fi 密码"
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }

        return false
    }

    @discardableResult
    public func deletePassword(ssidData: Data, security: WiFiSecurityKind) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey(ssidData: ssidData, security: security)
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 删除 APSwitch 专属钥匙串服务下的全部密码条目（用于彻底清理卸载）
    @discardableResult
    public func deleteAllPasswords() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
