import SwiftUI

/// 原生 macOS 菜单栏主面板
struct MenuPanelView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject private var launchAtLogin: LaunchAtLoginManager
    @State private var isShowingSettings = false

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self._launchAtLogin = ObservedObject(wrappedValue: viewModel.launchAtLoginManager)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        Group {
            if isShowingSettings {
                settingsPageView
            } else {
                mainPageView
            }
        }
        .padding(14)
        .frame(width: 400)
        .onAppear {
            viewModel.handlePanelAppear()
        }
    }

    private var mainPageView: some View {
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

            if let locked = viewModel.lockedAccessPoint {
                lockedAccessPointBanner(locked)
            }

            if viewModel.switchPhase.isBusy {
                switchProgressBanner
            } else if let waitState = viewModel.pendingSignalWait {
                pendingSignalWaitBanner(waitState)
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
    }

    // MARK: - 面板内轻量设置子视图

    private var settingsPageView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button {
                    isShowingSettings = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)

                Spacer()

                Text("偏好设置")
                    .font(.system(size: 13.5, weight: .semibold))

                Spacer()

                // 右侧占位保持标题居中
                Text("返回")
                    .font(.system(size: 12.5))
                    .hidden()
            }

            Divider()

            // 1. 开机自启
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开机自动启动")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("登录 macOS 时自动常驻菜单栏，使用系统原生登录项。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                if !launchAtLogin.isInstalledInApplications {
                    Text("提示：当前未在 /Applications 目录运行，建议安装到应用程序目录后再开启开机自启。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let msg = launchAtLogin.statusMessage {
                    HStack(spacing: 8) {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        if launchAtLogin.requiresSystemApproval {
                            Button("打开登录项设置") {
                                launchAtLogin.openSystemLoginItemsSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 2. 等待信号占优策略配置
            VStack(alignment: .leading, spacing: 8) {
                Text("等待信号占优切换")
                    .font(.system(size: 12.5, weight: .medium))

                HStack {
                    Text("等待限时")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $viewModel.waitTimeoutSeconds) {
                        Text("30 秒").tag(30)
                        Text("45 秒").tag(45)
                        Text("60 秒").tag(60)
                        Text("120 秒").tag(120)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 215)
                }

                HStack {
                    Text("最大尝试次数")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $viewModel.waitMaxAttempts) {
                        Text("1 次").tag(1)
                        Text("2 次").tag(2)
                        Text("3 次").tag(3)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 150)
                }

                Text("仅在主动选择「等待信号占优」后生效，当目标 RSSI ≥ 当前时自动切换，超时或成功后立即停止。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 3. 网络异常监控
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $viewModel.isHealthMonitoringEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("网络异常监控")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("每 8 秒只读检测网关延迟、DNS 与公网连通性，连续 3 次异常时菜单栏图标变红（避免偶发波动打扰，绝不自动切网）。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 3. 钥匙串凭据管理
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已保存的 Wi-Fi 密码")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(viewModel.hasSavedPasswordForCurrentNetwork
                             ? "当前网络密码已保存在 APSwitch 独立钥匙串中。"
                             : "当前网络未在 APSwitch 钥匙串中保存密码。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.hasSavedPasswordForCurrentNetwork {
                        Button("忘记密码") {
                            viewModel.forgetSavedPasswordForCurrentNetwork()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.orange)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 4. 7 天滚动排查日志
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("诊断日志（自动保留 7 天）")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("~/Library/Logs/APSwitch（仅记录异常、漫游与切换结果，不含密码）")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                }

                HStack(spacing: 8) {
                    Button("打开日志目录") {
                        viewModel.openLogDirectory()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("清空日志") {
                        viewModel.clearAllLogs()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Divider()

            HStack {
                Button("卸载") {
                    viewModel.confirmAndCleanUninstall()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.red)
                .help("清除开机自启、钥匙串密码、日志与偏好设置，并将应用移入废纸篓")

                Spacer()

                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)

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
        let failures = viewModel.consecutiveHealthFailures
        let threshold = viewModel.healthAlertThreshold
        let isSustainedAlert = (health.status == .abnormal && failures >= threshold)
        let isTransientFluctuation = (health.status == .abnormal && failures > 0 && failures < threshold)

        let tint: Color = switch health.status {
        case .healthy: .green
        case .abnormal: isSustainedAlert ? .red : .orange
        case .unknown: .secondary
        }

        let displayText: String = {
            if isTransientFluctuation {
                let reason = health.alerts.map(\.displayName).joined(separator: "、")
                return "偶发波动（\(failures)/\(threshold)）：\(reason)"
            }
            if isSustainedAlert {
                let reason = health.alerts.map(\.displayName).joined(separator: "、")
                return "持续异常（连续 \(failures) 次）：\(reason)"
            }
            return health.summaryText
        }()

        let backgroundFill: Color = if isSustainedAlert {
            Color.red.opacity(0.11)
        } else if isTransientFluctuation {
            Color.orange.opacity(0.1)
        } else {
            Color.primary.opacity(0.035)
        }

        return HStack(spacing: 7) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(displayText)
                .font(.system(size: 11.5, weight: isSustainedAlert ? .semibold : .regular))
                .foregroundStyle(isSustainedAlert ? .red : (isTransientFluctuation ? .orange : .secondary))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(backgroundFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - 锁定接入点状态横幅

    private func lockedAccessPointBanner(_ locked: LockedAccessPointState) -> some View {
        let targetFull = BSSIDFormatter.fullDisplay(locked.targetBSSID)
        let targetCh = locked.targetChannel.map { "信道 \($0)" } ?? "信道未知"

        let tint: Color = if locked.isPausedOnOtherNetwork {
            .secondary
        } else if locked.isCurrentlyOnTarget {
            .accentColor
        } else {
            .orange
        }

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: locked.isCurrentlyOnTarget ? "lock.fill" : "lock.rotation")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(tint)

                if locked.isPausedOnOtherNetwork {
                    Text("锁定已暂停（当前不在原网络）")
                        .font(.system(size: 12, weight: .semibold))
                } else if locked.isCurrentlyOnTarget {
                    Text("已锁定当前接入点（\(targetCh)）")
                        .font(.system(size: 12, weight: .semibold))
                } else {
                    Text("已偏离锁定目标 · 等待信号占优自动切回")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                }

                Spacer(minLength: 4)

                Button("解除") {
                    viewModel.unlockAccessPoint()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }

            if !locked.isCurrentlyOnTarget && !locked.isPausedOnOtherNetwork {
                let currentCh = locked.currentChannel.map { "信道 \($0)" } ?? "信道未知"
                let tRSSI = locked.targetRSSI.map { "\($0) dBm" } ?? "暂未扫到"
                let cRSSI = locked.currentRSSI.map { "\($0) dBm" } ?? "- dBm"

                Text("目标 \(targetCh)（\(tRSSI)）vs 当前 \(currentCh)（\(cRSSI)）")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)

                if locked.cooldownRemainingSeconds > 0 {
                    Text("切回冷却中（剩余 \(locked.cooldownRemainingSeconds) 秒）…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else if let note = locked.note {
                    Text(note)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    Button("立即切回") {
                        viewModel.triggerImmediateLockRecovery()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.switchPhase.isBusy)
                }
                .padding(.top, 1)
            } else {
                Text("目标：\(targetFull)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 限时等待信号占优横幅

    private func pendingSignalWaitBanner(_ wait: PendingSignalWaitState) -> some View {
        let targetCh = wait.targetChannel.map { "信道 \($0)" } ?? "信道未知"
        let currentCh = wait.currentChannel.map { "信道 \($0)" } ?? "信道未知"
        let targetRSSI = wait.targetRSSI.map { "\($0) dBm" } ?? "暂未扫到"
        let currentRSSI = wait.currentRSSI.map { "\($0) dBm" } ?? "- dBm"

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("等待信号占优（剩余 \(wait.remainingSeconds) 秒 · 第 \(wait.attemptIndex)/\(wait.maxAttempts) 次）")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }

            Text("目标 \(targetCh)（\(targetRSSI)）vs 当前 \(currentCh)（\(currentRSSI)）")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            if let note = wait.note {
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button("立即切换") {
                    viewModel.triggerImmediateFromPendingWait()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("取消") {
                    viewModel.cancelPendingSignalWait()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
                            isLocked: viewModel.lockedAccessPoint?.targetBSSID == candidate.bssid,
                            isSecurityCompatible: candidate.supports(security: currentSnapshot.security),
                            isSwitchEnabled: viewModel.canInitiateSwitch,
                            canToggleLock: currentSnapshot.security.isSupportedForManualSwitch && candidate.supports(security: currentSnapshot.security),
                            onSelectSwitch: { viewModel.initiateSwitch(to: candidate) },
                            onToggleLock: { viewModel.toggleLock(for: candidate) }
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
                                isLocked: viewModel.lockedAccessPoint?.targetBSSID == candidate.bssid,
                                isSecurityCompatible: candidate.supports(security: currentSnapshot.security),
                                isSwitchEnabled: viewModel.canInitiateSwitch,
                                canToggleLock: currentSnapshot.security.isSupportedForManualSwitch && candidate.supports(security: currentSnapshot.security),
                                onSelectSwitch: { viewModel.initiateSwitch(to: candidate) },
                                onToggleLock: { viewModel.toggleLock(for: candidate) }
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
            Button {
                launchAtLogin.refreshStatus()
                isShowingSettings = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11.5))
                    Text("设置")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)

            Spacer()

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
