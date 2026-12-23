import XCTest
@testable import APSwitch

/// 验证完整 BSSID 规范化与末尾重名自动消歧逻辑
final class BSSIDFormattingTests: XCTestCase {
    func testNormalizePadsSingleHexDigitsAndLowercases() {
        XCTAssertEqual(BSSIDFormatter.normalize("02:00:00:F2:F6:B0"), "02:00:00:f2:f6:b0")
        XCTAssertEqual(BSSIDFormatter.normalize("0:8:a:b:c:f"), "00:08:0a:0b:0c:0f")
    }

    func testDisambiguatedLabelsAvoidSuffixCollisions() {
        let bssid1 = "02:00:00:f2:f6:b0"
        let bssid2 = "02:00:00:dd:f6:b0" // 与 bssid1 末尾两段完全相同
        let bssid3 = "02:00:00:f2:f6:a0"

        let labels = BSSIDFormatter.disambiguatedShortLabels(for: [bssid1, bssid2, bssid3])

        XCTAssertEqual(labels[bssid3], "…:F6:A0")
        XCTAssertEqual(labels[bssid1], "…:F2:F6:B0")
        XCTAssertEqual(labels[bssid2], "…:DD:F6:B0")
        XCTAssertNotEqual(labels[bssid1], labels[bssid2])
    }

    func testKeychainAccountKeyIsolatesSSIDAndSecurityKind() {
        let ssidA = Data("OfficeWiFi".utf8)
        let ssidB = Data("OtherWiFi".utf8)

        let keyMixed = KeychainPasswordStore.accountKey(ssidData: ssidA, security: .wpaPersonalMixed)
        let keyOpen = KeychainPasswordStore.accountKey(ssidData: ssidA, security: .none)
        let keyOther = KeychainPasswordStore.accountKey(ssidData: ssidB, security: .wpaPersonalMixed)

        XCTAssertNotEqual(keyMixed, keyOpen, "同名但不同安全类型必须隔离，防止向开放网络误填密码")
        XCTAssertNotEqual(keyMixed, keyOther, "不同 SSID 必须隔离")
        XCTAssertFalse(keyMixed.contains("OfficeWiFi"), "账户键不应明文暴露 SSID")
    }
}
