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
                Image(systemName: viewModel.menuBarSymbolName)
                if let channel = viewModel.menuBarChannelLabel {
                    Text(channel)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                }
            }
            .accessibilityLabel("APSwitch Wi-Fi 接入点切换工具")
        }
        .menuBarExtraStyle(.window)
    }
}
