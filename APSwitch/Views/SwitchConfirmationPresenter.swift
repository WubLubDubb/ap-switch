import AppKit
import Foundation

/// 确认弹窗的返回结果（密码仅在调用栈中短暂使用）
public struct SwitchConfirmationResult {
    public let password: String
    public let shouldRememberInKeychain: Bool
}

/// 使用原生 AppKit 模态弹窗收集切换确认与当前 Wi-Fi 密码
/// 特点：自动激活窗口并将键盘焦点定位到安全密码输入框；支持可选的独立钥匙串记忆（默认关闭）；关闭后立即清空控件内容
@MainActor
public final class SwitchConfirmationPresenter {
    public init() {}

    /// 展示确认弹窗；用户取消或输入为空时返回 nil
    public func requestConfirmation(
        source: ConnectionSnapshot,
        target: AccessPointCandidate,
        prefilledPassword: String?,
        hadSavedPassword: Bool
    ) -> SwitchConfirmationResult? {
        let sourceBSSID = source.bssid ?? "未知"
        let sourceFull = BSSIDFormatter.fullDisplay(sourceBSSID)
        let targetFull = BSSIDFormatter.fullDisplay(target.bssid)

        let sourceChannelText = source.channel.map { "信道 \($0)" } ?? "信道未知"
        let targetChannelText = target.channel.map { "信道 \($0)" } ?? "信道未知"
        let networkName = source.ssidDisplayName ?? target.ssidDisplayName

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "切换接入点"
        alert.informativeText = """
        网络：\(networkName)（\(source.security.displayName)）
        当前：\(sourceFull)（\(sourceChannelText)）
        目标：\(targetFull)（\(targetChannelText)，\(target.rssi) dBm）

        切换会先断开当前连接，将短暂影响会议、SSH 或 VPN；若失败可能需要从 macOS Wi-Fi 菜单手动连回原网络。
        """

        // 组合密码输入框 + 可选钥匙串记忆复选框（默认关闭）
        let containerHeight: CGFloat = hadSavedPassword ? 72 : 54
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: containerHeight))

        let passwordField = NSSecureTextField(
            frame: NSRect(x: 0, y: containerHeight - 26, width: 350, height: 26)
        )
        passwordField.placeholderString = "请输入当前 Wi-Fi 密码"
        passwordField.bezelStyle = .roundedBezel
        if let prefilledPassword, !prefilledPassword.isEmpty {
            passwordField.stringValue = prefilledPassword
        }
        container.addSubview(passwordField)

        if hadSavedPassword {
            let hintLabel = NSTextField(labelWithString: "已从 APSwitch 钥匙串自动填充（仍需点击“确认切换”才会使用）")
            hintLabel.font = NSFont.systemFont(ofSize: 11)
            hintLabel.textColor = .secondaryLabelColor
            hintLabel.frame = NSRect(x: 0, y: 24, width: 350, height: 16)
            container.addSubview(hintLabel)
        }

        let rememberCheckbox = NSButton(
            checkboxWithTitle: "在 APSwitch 钥匙串中记住此网络密码",
            target: nil,
            action: nil
        )
        rememberCheckbox.font = NSFont.systemFont(ofSize: 12)
        // 默认关闭；若此前已主动保存，则保持勾选，取消勾选并在确认时自动删除
        rememberCheckbox.state = hadSavedPassword ? .on : .off
        rememberCheckbox.frame = NSRect(x: 0, y: 0, width: 350, height: 20)
        container.addSubview(rememberCheckbox)

        alert.accessoryView = container
        alert.addButton(withTitle: "确认切换")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = passwordField

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        let password = passwordField.stringValue
        let shouldRemember = (rememberCheckbox.state == .on)

        // 弹窗关闭后立即清空控件内的敏感字符串
        passwordField.stringValue = ""

        guard response == .alertFirstButtonReturn, !password.isEmpty else {
            return nil
        }
        return SwitchConfirmationResult(
            password: password,
            shouldRememberInKeychain: shouldRemember
        )
    }
}
