import AppKit
import Foundation
import ServiceManagement

/// 基于 macOS 原生 ServiceManagement (SMAppService.mainApp) 管理开机自启
/// 不使用任何第三方库或辅助守护进程，与「系统设置 → 通用 → 登录项与扩展」保持同步
@MainActor
public final class LaunchAtLoginManager: ObservableObject {
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var requiresSystemApproval: Bool = false
    @Published public private(set) var statusMessage: String?

    public init() {
        refreshStatus()
    }

    /// 当前应用是否位于 /Applications 目录（位于临时目录时开启自启可能在重启后失效）
    public var isInstalledInApplications: Bool {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        return bundlePath.hasPrefix("/Applications/")
            || bundlePath.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/")
    }

    /// 同步读取系统登录项状态
    public func refreshStatus() {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            isEnabled = true
            requiresSystemApproval = false
            statusMessage = nil
        case .requiresApproval:
            isEnabled = true
            requiresSystemApproval = true
            statusMessage = "请在「系统设置 → 登录项与扩展」中批准 APSwitch。"
        case .notRegistered, .notFound:
            isEnabled = false
            requiresSystemApproval = false
            statusMessage = nil
        @unknown default:
            isEnabled = false
            requiresSystemApproval = false
            statusMessage = nil
        }
    }

    /// 开启或关闭开机自动启动
    public func setEnabled(_ enabled: Bool) {
        statusMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshStatus()
        } catch {
            refreshStatus()
            statusMessage = enabled
                ? "无法开启开机自启：\(error.localizedDescription)"
                : "无法关闭开机自启：\(error.localizedDescription)"
        }
    }

    /// 打开系统设置 → 通用 → 登录项与扩展
    public func openSystemLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
