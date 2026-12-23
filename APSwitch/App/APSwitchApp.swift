import AppKit
import SwiftUI

/// APSwitch 菜单栏应用入口
@main
struct APSwitchApp: App {
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        MenuBarExtra {
            MenuPanelView(viewModel: viewModel)
        } label: {
            HStack(spacing: 3) {
                if viewModel.isMenuBarAlertRed,
                   let redIcon = Self.makeRedAlertSymbolImage(name: viewModel.menuBarSymbolName) {
                    // 使用非模板 NSImage 确保在 macOS 菜单栏中稳定渲染为红色
                    Image(nsImage: redIcon)
                } else {
                    Image(systemName: viewModel.menuBarSymbolName)
                }

                if let channel = viewModel.menuBarChannelLabel {
                    Text(channel)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(viewModel.isMenuBarAlertRed ? .red : .primary)
                }
            }
            .accessibilityLabel(viewModel.isMenuBarAlertRed ? "APSwitch：检测到网络异常" : "APSwitch Wi-Fi 接入点切换工具")
        }
        .menuBarExtraStyle(.window)
    }

    /// 生成非模板的红色 SF Symbol 图像，防止 macOS 菜单栏将其强制转为黑白模板色
    private static func makeRedAlertSymbolImage(name: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "网络异常") else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        guard let colored = base.withSymbolConfiguration(config) else {
            return nil
        }
        colored.isTemplate = false
        return colored
    }
}
