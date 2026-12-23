import SwiftUI

/// 原生 macOS 菜单栏主面板
struct MenuPanelView: View {
    @ObservedObject var viewModel: AppViewModel

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            currentConnectionCard

            if viewModel.isHealthMonitoringEnabled,
               let snap = viewModel.currentSnapshot,
               snap.isPowerOn,
               snap.readability != .disconnected,
               snap.readability != .noInterface {
                networkHealthBanner
            }

            if viewModel.switchPhase.isBusy {
                switchProgressBanner
            } else if let result = viewModel.lastSwitchResult {
                switchResultBanner(result)
            }

            if let snapshot = viewModel.currentSnapshot, snapshot.isFullyReadableConnected {
                if let unsupportedReason = snapshot.security.unsupportedSwitchReason {
                    infoNoticeCard(
                        icon: "lock.shield",
                        tint: .orange,
                        title: "仅支持只读查看",
                        message: unsupportedReason
                    )
                }
                candidatesSection(currentSnapshot: snapshot)
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 400)
        .onAppear {
            viewModel.handlePanelAppear()
        }
    }

    // MARK: - 顶部标题与刷新

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let snapshot = viewModel.currentSnapshot, snapshot.isFullyReadableConnected {
                    Text(snapshot.security.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                Task {
                    await viewModel.refresh(includeScan: true)
                }
            } label: {
                HStack(spacing: 4) {
                    if viewModel.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Text("刷新")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isRefreshing || viewModel.switchPhase.isBusy)
            .keyboardShortcut("r", modifiers: .command)
        }
    }

    private var headerTitle: String {
        if let name = viewModel.currentSnapshot?.ssidDisplayName, !name.isEmpty {
            return name
        }
        return "APSwitch"
    }

    // MARK: - 当前连接状态卡片

    @ViewBuilder
    private var currentConnectionCard: some View {
        if let snapshot = viewModel.currentSnapshot {
            switch snapshot.readability {
            case .connected:
                connectedSummaryCard(snapshot)
            case .locationPermissionRequired(let authState):
                permissionRequiredCard(authState)
            case .powerOff:
                offlineCard(
                    icon: "wifi.slash",
                    title: "Wi-Fi 已关闭",
                    message: "请先在系统菜单或设置中开启 Wi-Fi，再重新检查当前接入点。"
                )
            case .disconnected:
                offlineCard(
                    icon: "wifi.slash",
                    title: "当前未连接 Wi-Fi",
                    message: "请从 macOS Wi-Fi 菜单加入网络后，再使用 APSwitch 查看或切换接入点。"
                )
            case .noInterface:
                infoNoticeCard(
                    icon: "exclamationmark.triangle",
                    tint: .red,
                    title: "未检测到无线网卡",
                    message: "未能从系统获取可用的 Wi-Fi 接口。"
                )
            case .identifierUnavailable:
                offlineCard(
                    icon: "questionmark.circle",
                    title: "接入点标识暂不可读",
                    message: "系统未返回当前 BSSID 或 SSID。请确认定位权限仍开启，或稍后重新检查。"
                )
            }
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在读取当前 Wi-Fi 状态…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func connectedSummaryCard(_ snapshot: ConnectionSnapshot) -> some View {
        let bssid = snapshot.bssid ?? ""
        let label = BSSIDFormatter.fullDisplay(bssid)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                Text("已连接")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(label)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                Spacer()

                if let rssi = snapshot.rssi {
                    Text("\(rssi) dBm")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Label(snapshot.band.displayName, systemImage: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if let channel = snapshot.channel {
                    Text("信道 \(channel)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                if let iface = snapshot.interfaceName {
                    Text(iface)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func permissionRequiredCard(_ state: LocationAuthorizationState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "location.slash.fill")
                    .foregroundStyle(.orange)
                Text(state == .notDetermined ? "需要定位权限以识别接入点" : state.localizedDescription)
                    .font(.system(size: 12.5, weight: .semibold))
            }

            Text("macOS 要求授予定位权限后才允许读取 Wi-Fi 的 SSID 与 BSSID。本应用仅用于识别接入点并核实切换结果，不采集经纬度。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(state == .notDetermined ? "申请定位权限" : "打开定位设置") {
                    viewModel.requestLocationPermission()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("重新检查") {
                    Task { await viewModel.refresh(includeScan: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func offlineCard(icon: String, title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("打开 Wi-Fi 设置") {
                    viewModel.openSystemWiFiSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("重新检查") {
                    Task { await viewModel.refresh(includeScan: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func infoNoticeCard(icon: String, tint: Color, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 网络健康监控状态条

    private var networkHealthBanner: some View {
        let health = viewModel.healthSnapshot
        let tint: Color = switch health.status {
        case .healthy: .green
        case .abnormal: .red
        case .unknown: .secondary
        }

        return HStack(spacing: 7) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(health.summaryText)
                .font(.system(size: 11.5, weight: health.status == .abnormal ? .semibold : .regular))
                .foregroundStyle(health.status == .abnormal ? .red : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (health.status == .abnormal ? Color.red.opacity(0.11) : Color.primary.opacity(0.035)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    // MARK: - 切换进度与结果提示

    private var switchProgressBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(viewModel.switchPhase.statusText)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }

            if case let .verifying(hits, required, elapsed, total) = viewModel.switchPhase {
                ProgressView(value: Double(hits), total: Double(required))
                    .progressViewStyle(.linear)
                Text("已观察 \(elapsed)/\(total) 秒，连续命中 \(hits)/\(required) 次（关闭面板不会中断流程）")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Text("切换进行中，已暂停重复操作。关闭面板后重新打开可继续查看进度。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func switchResultBanner(_ result: SwitchResult) -> some View {
        let tint: Color = result.isSuccess ? .green : (result.needsManualRecoveryHint ? .red : .orange)
        let icon = result.isSuccess ? "checkmark.seal.fill" : "info.circle.fill"

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.headline)
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = result.detailText {
                        Text(detail)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    Button {
                        viewModel.dismissLastSwitchResult()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("关闭提示")

                    Text(Self.timeFormatter.string(from: result.finishedAt))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }

            if result.needsManualRecoveryHint {
                HStack(spacing: 8) {
                    Button("打开 Wi-Fi 设置") {
                        viewModel.openSystemWiFiSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("重新检查") {
                        Task { await viewModel.refresh(includeScan: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 同名接入点列表

    private func candidatesSection(currentSnapshot: ConnectionSnapshot) -> some View {
        let items = viewModel.orderedCandidates

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("同名接入点（\(items.count)）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let updatedAt = viewModel.lastUpdatedAt {
                    Text("更新于 \(Self.timeFormatter.string(from: updatedAt))")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }

            if let scanError = viewModel.scanErrorMessage {
                infoNoticeCard(
                    icon: "exclamationmark.triangle",
                    tint: .orange,
                    title: "扫描附近接入点失败",
                    message: scanError
                )
            } else if items.count <= 1 {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(items) { candidate in
                        AccessPointRowView(
                            candidate: candidate,
                            isCurrent: candidate.bssid == currentSnapshot.bssid,
                            isSelected: candidate.bssid == viewModel.selectedCandidateBSSID,
                            isSecurityCompatible: candidate.supports(security: currentSnapshot.security),
                            isSwitchEnabled: viewModel.canInitiateSwitch,
                            onSelectSwitch: { viewModel.initiateSwitch(to: candidate) }
                        )
                    }
                    Text("当前未发现其他同名接入点。可稍后点击“刷新”重新扫描。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.top, 2)
                }
            } else {
                // 在 MenuBarExtra(.window) 中必须为 ScrollView 指定明确高度，避免结果横幅出现后列表高度塌陷导致无法滚动
                let listHeight = min(CGFloat(items.count) * 54 + 4, 240)
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 3) {
                        ForEach(items) { candidate in
                            AccessPointRowView(
                                candidate: candidate,
                                isCurrent: candidate.bssid == currentSnapshot.bssid,
                                isSelected: candidate.bssid == viewModel.selectedCandidateBSSID,
                                isSecurityCompatible: candidate.supports(security: currentSnapshot.security),
                                isSwitchEnabled: viewModel.canInitiateSwitch,
                                onSelectSwitch: { viewModel.initiateSwitch(to: candidate) }
                            )
                        }
                    }
                }
                .frame(height: listHeight)

                Text("提示：信号强弱仅供参考，不代表网络更稳定。点击非当前行将弹出确认窗口。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 2)
            }
        }
    }

    // MARK: - 底部控制栏

    private var footerSection: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $viewModel.isHealthMonitoringEnabled) {
                Text("异常监控")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)
            .help("开启后每 8 秒只读检测网关、DNS 与公网连通性，异常时菜单栏图标变红（绝不自动切网）")

            Spacer()

            if viewModel.hasSavedPasswordForCurrentNetwork {
                Button("忘记密码") {
                    viewModel.forgetSavedPasswordForCurrentNetwork()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.orange)
                .help("从 APSwitch 钥匙串中删除当前网络的已保存密码")
            }

            Button("退出") {
                viewModel.quitApplication()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}
