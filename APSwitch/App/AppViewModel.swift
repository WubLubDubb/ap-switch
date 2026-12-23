import AppKit
import Combine
import Foundation

/// 菜单栏面板主视图模型，统一协调只读状态刷新、事件监听与手动切换流程
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public private(set) var currentSnapshot: ConnectionSnapshot?
    @Published public private(set) var candidates: [AccessPointCandidate] = []
    @Published public private(set) var lastUpdatedAt: Date?
    @Published public private(set) var isRefreshing: Bool = false
    @Published public private(set) var scanErrorMessage: String?
    @Published public var selectedCandidateBSSID: String?
    @Published public private(set) var authorizationState: LocationAuthorizationState
    @Published public private(set) var hasSavedPasswordForCurrentNetwork: Bool = false
    @Published public private(set) var healthSnapshot: NetworkHealthSnapshot = .unknown
    @Published public var isHealthMonitoringEnabled: Bool = true {
        didSet {
            if isHealthMonitoringEnabled {
                startHealthMonitoringLoop()
            } else {
                stopHealthMonitoringLoop()
                healthSnapshot = .unknown
            }
        }
    }

    /// 暴露切换协调器的实时阶段与上次结果
    @Published public private(set) var switchPhase: SwitchPhase = .idle
    @Published public private(set) var lastSwitchResult: SwitchResult?

    public let locationAccess: LocationAccess
    public let switchCoordinator: SwitchCoordinator
    public let launchAtLoginManager: LaunchAtLoginManager
    public let fileLogger: RollingFileLogger

    private let wifiService: WiFiService
    private let confirmationPresenter: SwitchConfirmationPresenter
    private let passwordStore: WiFiPasswordStoring
    private let healthProbe: NetworkHealthProbing
    private var connectionObserver: ConnectionObserver?
    private var healthMonitorTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    /// 刷新序号，防止耗时较长的旧扫描结果覆盖最新状态
    private var refreshGeneration: UInt64 = 0

    public init(
        wifiService: WiFiService = CoreWLANService(),
        locationAccess: LocationAccess = LocationAccess(),
        confirmationPresenter: SwitchConfirmationPresenter = SwitchConfirmationPresenter(),
        passwordStore: WiFiPasswordStoring = KeychainPasswordStore(),
        healthProbe: NetworkHealthProbing = NativeNetworkHealthProbe(),
        launchAtLoginManager: LaunchAtLoginManager = LaunchAtLoginManager(),
        fileLogger: RollingFileLogger = RollingFileLogger(),
        clock: SwitchClock = SystemSwitchClock()
    ) {
        self.wifiService = wifiService
        self.locationAccess = locationAccess
        self.confirmationPresenter = confirmationPresenter
        self.passwordStore = passwordStore
        self.healthProbe = healthProbe
        self.launchAtLoginManager = launchAtLoginManager
        self.fileLogger = fileLogger
        self.authorizationState = locationAccess.authorizationState

        self.switchCoordinator = SwitchCoordinator(
            wifiService: wifiService,
            clock: clock,
            authorizationProvider: { [weak locationAccess] in
                locationAccess?.authorizationState ?? .denied
            }
        )

        bindPublishers()
        setupObserver()
        if isHealthMonitoringEnabled {
            startHealthMonitoringLoop()
        }
    }

    private func bindPublishers() {
        locationAccess.$authorizationState
            .receive(on: RunLoop.main)
            .sink { [weak self] newState in
                guard let self else { return }
                self.authorizationState = newState
            }
            .store(in: &cancellables)

        locationAccess.setChangeHandler { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.refresh(includeScan: true)
            }
        }

        switchCoordinator.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                self?.switchPhase = phase
            }
            .store(in: &cancellables)

        switchCoordinator.$lastResult
            .receive(on: RunLoop.main)
            .sink { [weak self] result in
                self?.lastSwitchResult = result
            }
            .store(in: &cancellables)
    }

    private func setupObserver() {
        let observer = ConnectionObserver { [weak self] in
            guard let self else { return }
            // 切换过程中不打断状态机，由状态机自行采样；非切换期仅做只读状态更新，绝不触发关联
            guard !self.switchCoordinator.isBusy else { return }
            Task { @MainActor in
                await self.refresh(includeScan: false)
            }
        }
        observer.start()
        self.connectionObserver = observer
    }

    // MARK: - 菜单栏展示计算属性

    /// 菜单栏图标名称（使用信号塔/基站图标，避免与系统自带 Wi-Fi 扇形图标冲突）
    public var menuBarSymbolName: String {
        if switchCoordinator.isBusy {
            return "arrow.triangle.2.circlepath"
        }
        guard let snapshot = currentSnapshot else {
            return "antenna.radiowaves.left.and.right"
        }
        switch snapshot.readability {
        case .connected:
            return "antenna.radiowaves.left.and.right"
        case .powerOff, .noInterface, .disconnected, .locationPermissionRequired, .identifierUnavailable:
            return "antenna.radiowaves.left.and.right.slash"
        }
    }

    /// 菜单栏图标是否应以红色警示（当开启异常监控且检测到网络异常时变红）
    public var isMenuBarAlertRed: Bool {
        guard !switchCoordinator.isBusy else { return false }
        return isHealthMonitoringEnabled && healthSnapshot.status == .abnormal
    }

    /// 按规范排序的展示列表：当前连接置顶，其余按 RSSI 降序排列（相同时按完整 BSSID 升序）
    public var orderedCandidates: [AccessPointCandidate] {
        let currentBSSID = currentSnapshot?.bssid
        var list = candidates

        // 如果当前连接的 AP 尚未出现在扫描结果中，也补充一条置顶行确保用户能看到当前位置
        if let snap = currentSnapshot,
           snap.isFullyReadableConnected,
           let bssid = snap.bssid,
           let ssidData = snap.ssidData,
           !list.contains(where: { $0.bssid == bssid }) {
            let currentItem = AccessPointCandidate(
                bssid: bssid,
                ssidData: ssidData,
                ssidDisplayName: snap.ssidDisplayName ?? "当前网络",
                channel: snap.channel,
                band: snap.band,
                rssi: snap.rssi ?? -100,
                supportedSecurities: snap.security == .unknown ? [] : [snap.security],
                primarySecurity: snap.security
            )
            list.append(currentItem)
        }

        return list.sorted { lhs, rhs in
            let lhsIsCurrent = (lhs.bssid == currentBSSID)
            let rhsIsCurrent = (rhs.bssid == currentBSSID)
            if lhsIsCurrent != rhsIsCurrent {
                return lhsIsCurrent
            }
            if lhs.rssi != rhs.rssi {
                return lhs.rssi > rhs.rssi
            }
            return lhs.bssid < rhs.bssid
        }
    }

    /// 所有涉及到的 BSSID 的无重名短标签映射
    public var shortLabelsByBSSID: [String: String] {
        var allBSSIDs = orderedCandidates.map(\.bssid)
        if let current = currentSnapshot?.bssid {
            allBSSIDs.append(current)
        }
        if let target = lastSwitchResult?.targetBSSID {
            allBSSIDs.append(target)
        }
        if let actual = lastSwitchResult?.finalSnapshot?.bssid {
            allBSSIDs.append(actual)
        }
        return BSSIDFormatter.disambiguatedShortLabels(for: allBSSIDs)
    }

    /// 当前是否允许用户发起手动切换
    public var canInitiateSwitch: Bool {
        guard !switchCoordinator.isBusy else { return false }
        guard let snapshot = currentSnapshot, snapshot.isFullyReadableConnected else { return false }
        return snapshot.security.isSupportedForManualSwitch
    }

    // MARK: - 交互动作

    /// 面板打开时调用：立即呈现已有缓存，并在后台异步刷新最新状态和同名 AP 列表
    public func handlePanelAppear() {
        locationAccess.refreshStatus()
        launchAtLoginManager.refreshStatus()
        if !switchCoordinator.isBusy {
            Task { @MainActor in
                await refresh(includeScan: true)
            }
        }
    }

    /// 执行一次只读刷新（核对序号防止旧任务覆盖新状态）
    public func refresh(includeScan: Bool) async {
        locationAccess.refreshStatus()
        let auth = locationAccess.authorizationState

        refreshGeneration &+= 1
        let myGeneration = refreshGeneration
        isRefreshing = true
        defer {
            if myGeneration == refreshGeneration {
                isRefreshing = false
            }
        }

        let snapshot = await wifiService.readCurrentSnapshot(authorization: auth)
        guard myGeneration == refreshGeneration else { return }

        let previousSnapshot = currentSnapshot
        currentSnapshot = snapshot
        lastUpdatedAt = snapshot.timestamp
        syncSavedPasswordFlag(for: snapshot)
        recordRoamIfNeeded(from: previousSnapshot, to: snapshot)

        guard snapshot.isFullyReadableConnected, let ssidData = snapshot.ssidData else {
            candidates = []
            scanErrorMessage = nil
            return
        }

        if includeScan {
            do {
                let batch = try await wifiService.scanForNetworks(ssidData: ssidData, authorization: auth)
                guard myGeneration == refreshGeneration else { return }
                candidates = batch.candidates
                lastUpdatedAt = batch.scannedAt
                scanErrorMessage = nil
            } catch {
                guard myGeneration == refreshGeneration else { return }
                scanErrorMessage = error.localizedDescription
            }
        }

        if isHealthMonitoringEnabled, !switchCoordinator.isBusy {
            await runSingleHealthCheck()
        }
    }

    /// 启动后台定时网络健康探测（仅只读探测，发现异常仅标红菜单栏图标，绝不自动切换）
    private func startHealthMonitoringLoop() {
        healthMonitorTask?.cancel()
        healthMonitorTask = Task { @MainActor [weak self] in
            // 启动时先读取一次当前连接，确保拿到无线接口名
            if let self, self.currentSnapshot == nil {
                await self.refresh(includeScan: false)
            }
            while !Task.isCancelled {
                guard let self else { break }
                if self.isHealthMonitoringEnabled && !self.switchCoordinator.isBusy {
                    await self.runSingleHealthCheck()
                }
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    private func stopHealthMonitoringLoop() {
        healthMonitorTask?.cancel()
        healthMonitorTask = nil
    }

    /// 执行一次只读网络健康探测
    public func runSingleHealthCheck() async {
        guard isHealthMonitoringEnabled, !switchCoordinator.isBusy else { return }
        // 若尚未读过连接快照，先补读一次
        if currentSnapshot == nil {
            let auth = locationAccess.authorizationState
            let snap = await wifiService.readCurrentSnapshot(authorization: auth)
            currentSnapshot = snap
            lastUpdatedAt = snap.timestamp
            syncSavedPasswordFlag(for: snap)
        }
        guard let snap = currentSnapshot,
              snap.isPowerOn,
              snap.readability != .disconnected,
              snap.readability != .noInterface,
              let interfaceName = snap.interfaceName else {
            healthSnapshot = .unknown
            return
        }

        let result = await healthProbe.probe(interfaceName: interfaceName)
        guard isHealthMonitoringEnabled, !switchCoordinator.isBusy else { return }
        let previousStatus = healthSnapshot.status
        healthSnapshot = result
        recordHealthIfNeeded(previousStatus: previousStatus, latest: result, snapshot: snap)
    }

    private func recordRoamIfNeeded(from old: ConnectionSnapshot?, to new: ConnectionSnapshot) {
        guard let old, old.isFullyReadableConnected, new.isFullyReadableConnected else { return }
        guard old.bssid != new.bssid || old.channel != new.channel else { return }
        fileLogger.log(
            category: "roam",
            event: "ap_changed",
            details: [
                "from_bssid": old.bssid.map(BSSIDFormatter.fullDisplay) ?? "-",
                "from_channel": old.channel.map(String.init) ?? "-",
                "to_bssid": new.bssid.map(BSSIDFormatter.fullDisplay) ?? "-",
                "to_channel": new.channel.map(String.init) ?? "-",
                "rssi": new.rssi.map(String.init) ?? "-"
            ]
        )
    }

    private func recordHealthIfNeeded(
        previousStatus: NetworkHealthStatus,
        latest: NetworkHealthSnapshot,
        snapshot: ConnectionSnapshot
    ) {
        // 仅在出现异常或从异常恢复正常时落盘，保持日志精简高价值
        guard latest.status == .abnormal || (previousStatus == .abnormal && latest.status == .healthy) else {
            return
        }
        var details: [String: String] = [
            "status": latest.status.rawValue,
            "bssid": snapshot.bssid.map(BSSIDFormatter.fullDisplay) ?? "-",
            "channel": snapshot.channel.map(String.init) ?? "-",
            "rssi": snapshot.rssi.map(String.init) ?? "-",
            "gateway_ms": latest.gatewayLatencyMs.map { String(format: "%.1f", $0) } ?? "-",
            "apple": latest.appleStatusCode.map(String.init) ?? "-",
            "baidu": latest.baiduStatusCode.map(String.init) ?? "-"
        ]
        if !latest.alerts.isEmpty {
            details["alerts"] = latest.alerts.map(\.rawValue).joined(separator: ",")
        }
        fileLogger.log(
            category: "health",
            event: latest.status == .abnormal ? "alert" : "recovered",
            details: details
        )
    }

    /// 打开 7 天滚动日志目录
    public func openLogDirectory() {
        fileLogger.openInFinder()
    }

    /// 清空全部本地诊断日志
    public func clearAllLogs() {
        fileLogger.clearAllLogs()
    }

    /// 二次确认后一键彻底清理所有本机痕迹（开机自启、钥匙串密码、日志目录、偏好设置，并将应用本体移入废纸篓后退出）
    public func confirmAndCleanUninstall() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清理所有数据并卸载 APSwitch？"
        alert.informativeText = """
        此操作将彻底清除 APSwitch 在本机留下的全部数据，不会修改你的系统 Wi-Fi、VPN 或代理配置：

        1. 关闭开机自动启动登录项
        2. 删除 APSwitch 专属钥匙串中保存的所有 Wi-Fi 密码
        3. 删除日志目录 ~/Library/Logs/APSwitch
        4. 清除应用偏好设置
        5. 将应用本体移至废纸篓并立即退出
        """
        alert.addButton(withTitle: "彻底清理并卸载")
        alert.addButton(withTitle: "取消")
        if let destructive = alert.buttons.first {
            destructive.hasDestructiveAction = true
        }

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        stopHealthMonitoringLoop()
        connectionObserver?.stop()

        // 1. 取消开机自启
        if launchAtLoginManager.isEnabled {
            launchAtLoginManager.setEnabled(false)
        }
        // 2. 清空全部专属钥匙串条目
        passwordStore.deleteAllPasswords()
        hasSavedPasswordForCurrentNetwork = false
        // 3. 彻底删除整个日志目录
        fileLogger.removeLogDirectoryCompletely()
        // 4. 清除应用偏好设置域
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
            UserDefaults.standard.synchronize()
        }
        // 5. 若位于 /Applications 或 ~/Applications，将应用本体移至废纸篓后退出
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        if launchAtLoginManager.isInstalledInApplications {
            NSWorkspace.shared.recycle([bundleURL]) { _, _ in
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
            }
        } else {
            NSApp.terminate(nil)
        }
    }

    /// 关闭上次切换结果横幅
    public func dismissLastSwitchResult() {
        lastSwitchResult = nil
    }

    /// 删除当前网络保存在 APSwitch 钥匙串中的密码
    public func forgetSavedPasswordForCurrentNetwork() {
        guard let snapshot = currentSnapshot,
              let ssidData = snapshot.ssidData else { return }
        passwordStore.deletePassword(ssidData: ssidData, security: snapshot.security)
        hasSavedPasswordForCurrentNetwork = false
    }

    private func syncSavedPasswordFlag(for snapshot: ConnectionSnapshot) {
        guard snapshot.isFullyReadableConnected,
              let ssidData = snapshot.ssidData,
              snapshot.security.isSupportedForManualSwitch else {
            hasSavedPasswordForCurrentNetwork = false
            return
        }
        hasSavedPasswordForCurrentNetwork = passwordStore.hasPassword(
            ssidData: ssidData,
            security: snapshot.security
        )
    }

    /// 申请定位权限或引导至系统定位设置
    public func requestLocationPermission() {
        locationAccess.requestAuthorizationIfNeeded()
    }

    /// 打开 macOS 系统 Wi-Fi 设置面板
    public func openSystemWiFiSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
            NSWorkspace.shared.open(url)
        } else if let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.network") {
            NSWorkspace.shared.open(fallback)
        }
    }

    /// 用户点击某个候选接入点，发起确认弹窗并按需执行单次手动切换
    public func initiateSwitch(to candidate: AccessPointCandidate) {
        guard !switchCoordinator.isBusy else { return }
        guard let source = currentSnapshot, source.isFullyReadableConnected else { return }
        guard source.bssid != candidate.bssid else { return }
        guard source.security.isSupportedForManualSwitch else { return }
        guard candidate.supports(security: source.security) else { return }

        selectedCandidateBSSID = candidate.bssid

        let hadSavedPassword: Bool
        let prefilledPassword: String?
        if let ssidData = source.ssidData,
           passwordStore.hasPassword(ssidData: ssidData, security: source.security) {
            hadSavedPassword = true
            prefilledPassword = passwordStore.loadPassword(ssidData: ssidData, security: source.security)
        } else {
            hadSavedPassword = false
            prefilledPassword = nil
        }

        // 弹出原生安全密码确认窗口；取消或空密码直接保持原连接
        guard let confirmation = confirmationPresenter.requestConfirmation(
            source: source,
            target: candidate,
            prefilledPassword: prefilledPassword,
            hadSavedPassword: hadSavedPassword
        ) else {
            return
        }

        if let ssidData = source.ssidData {
            if confirmation.shouldRememberInKeychain {
                passwordStore.savePassword(confirmation.password, ssidData: ssidData, security: source.security)
                hasSavedPasswordForCurrentNetwork = true
            } else if hadSavedPassword {
                passwordStore.deletePassword(ssidData: ssidData, security: source.security)
                hasSavedPasswordForCurrentNetwork = false
            }
        }

        let password = confirmation.password

        let intent = SwitchIntent(
            sourceSnapshot: source,
            targetBSSID: candidate.bssid,
            targetChannel: candidate.channel,
            targetBand: candidate.band
        )

        let previousCandidateCount = candidates.count

        // 关闭面板不取消请求：任务绑定在 AppViewModel / SwitchCoordinator 生命周期内
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.switchCoordinator.executeSwitch(intent: intent, password: password)
            if let result {
                self.fileLogger.log(
                    category: "switch",
                    event: result.isSuccess ? "succeeded" : "finished",
                    details: [
                        "target_bssid": BSSIDFormatter.fullDisplay(result.targetBSSID),
                        "actual_bssid": result.finalSnapshot?.bssid.map(BSSIDFormatter.fullDisplay) ?? "-",
                        "actual_channel": result.finalSnapshot?.channel.map(String.init) ?? "-",
                        "disassoc": String(result.didDisassociate),
                        "assoc": String(result.didIssueAssociate),
                        "hits": String(result.consecutiveHits),
                        "reason": String(describing: result.endReason),
                        "err_code": result.associateError.map { String($0.code) } ?? "0"
                    ]
                )
            }
            // 切换结束后做一次只读刷新以更新界面显示（绝不自动重连）
            await self.refresh(includeScan: true)
            // 刚完成关联时网卡可能尚未扫全其他信道；若此前有多个候选但本次仅扫到 0~1 条，稍后再补扫一次
            if previousCandidateCount > 1, self.candidates.count <= 1, !self.switchCoordinator.isBusy {
                try? await Task.sleep(for: .milliseconds(1500))
                if !self.switchCoordinator.isBusy {
                    await self.refresh(includeScan: true)
                }
            }
        }
    }

    /// 退出应用
    public func quitApplication() {
        stopHealthMonitoringLoop()
        connectionObserver?.stop()
        NSApp.terminate(nil)
    }
}
