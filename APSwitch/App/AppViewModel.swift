import AppKit
import Combine
import Foundation

/// 限时等待信号占优的实时展示状态（绝不包含密码）
public struct PendingSignalWaitState: Sendable, Equatable {
    public let targetBSSID: String
    public let targetChannel: Int?
    public let targetRSSI: Int?
    public let currentChannel: Int?
    public let currentRSSI: Int?
    public let remainingSeconds: Int
    public let attemptIndex: Int
    public let maxAttempts: Int
    public let note: String?
}

/// 已锁定接入点的守护状态（方式 A：偏离后等待目标信号 >= 当前信号时自动切回，绝不包含密码）
public struct LockedAccessPointState: Sendable, Equatable {
    public let ssidData: Data
    public let ssidDisplayName: String
    public let security: WiFiSecurityKind
    public let targetBSSID: String
    public let targetChannel: Int?
    public let isCurrentlyOnTarget: Bool
    public let isPausedOnOtherNetwork: Bool
    public let targetRSSI: Int?
    public let currentChannel: Int?
    public let currentRSSI: Int?
    public let cooldownRemainingSeconds: Int
    public let note: String?
}

/// 菜单栏面板主视图模型，统一协调只读状态刷新、事件监听与手动切换流程
@MainActor
public final class AppViewModel: ObservableObject {
    private enum DefaultsKey {
        static let waitTimeoutSeconds = "apswitch.waitTimeoutSeconds"
        static let waitMaxAttempts = "apswitch.waitMaxAttempts"
    }

    @Published public private(set) var currentSnapshot: ConnectionSnapshot?
    @Published public private(set) var candidates: [AccessPointCandidate] = []
    @Published public private(set) var lastUpdatedAt: Date?
    @Published public private(set) var isRefreshing: Bool = false
    @Published public private(set) var scanErrorMessage: String?
    @Published public var selectedCandidateBSSID: String?
    @Published public private(set) var authorizationState: LocationAuthorizationState
    @Published public private(set) var hasSavedPasswordForCurrentNetwork: Bool = false
    @Published public private(set) var healthSnapshot: NetworkHealthSnapshot = .unknown
    /// 连续检测到网络异常的次数；达到阈值（3 次）后将顶部菜单栏图标标红，兼顾及时性与防单次波动打扰
    @Published public private(set) var consecutiveHealthFailures: Int = 0
    public let healthAlertThreshold: Int = 3
    @Published public private(set) var pendingSignalWait: PendingSignalWaitState?
    @Published public private(set) var lockedAccessPoint: LockedAccessPointState?

    /// 等待信号占优的限时秒数（默认 45 秒，可在设置页调整）
    @Published public var waitTimeoutSeconds: Int {
        didSet {
            UserDefaults.standard.set(waitTimeoutSeconds, forKey: DefaultsKey.waitTimeoutSeconds)
        }
    }

    /// 等待信号占优模式的最大尝试次数（默认 1 次，可在设置页调整，最高 3 次）
    @Published public var waitMaxAttempts: Int {
        didSet {
            UserDefaults.standard.set(waitMaxAttempts, forKey: DefaultsKey.waitMaxAttempts)
        }
    }
    @Published public var isHealthMonitoringEnabled: Bool = true {
        didSet {
            if isHealthMonitoringEnabled {
                startHealthMonitoringLoop()
            } else {
                stopHealthMonitoringLoop()
                healthSnapshot = .unknown
                consecutiveHealthFailures = 0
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
    private var signalWaitTask: Task<Void, Never>?
    private var lockGuardTask: Task<Void, Never>?
    private var forceImmediateFromWait = false
    private var forceImmediateFromLock = false
    private var lastLockAutoSwitchAt: Date?
    private let lockAutoSwitchCooldownSeconds: TimeInterval = 20
    private var cancellables: Set<AnyCancellable> = []

    /// 同 SSID 近期扫描缓存（2 分钟内），防止 DFS 信道（如 64）因单次被动扫描漏扫而从列表闪现消失
    private var recentSSIDData: Data?
    private var recentCandidatesByBSSID: [String: (candidate: AccessPointCandidate, seenAt: Date)] = [:]
    private let recentCandidateRetentionSeconds: TimeInterval = 120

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
        let savedTimeout = UserDefaults.standard.integer(forKey: DefaultsKey.waitTimeoutSeconds)
        self.waitTimeoutSeconds = savedTimeout > 0 ? savedTimeout : 45
        let savedAttempts = UserDefaults.standard.integer(forKey: DefaultsKey.waitMaxAttempts)
        self.waitMaxAttempts = (1...3).contains(savedAttempts) ? savedAttempts : 1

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

    /// 菜单栏图标是否应以红色警示（连续 5 次探测均异常时才变红，避免单次波动打扰注意力）
    public var isMenuBarAlertRed: Bool {
        guard !switchCoordinator.isBusy else { return false }
        return isHealthMonitoringEnabled && consecutiveHealthFailures >= healthAlertThreshold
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
        guard !switchCoordinator.isBusy, pendingSignalWait == nil else { return false }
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
        syncLockStateWithSnapshot(snapshot)

        guard snapshot.isFullyReadableConnected, let ssidData = snapshot.ssidData else {
            candidates = []
            recentSSIDData = nil
            recentCandidatesByBSSID.removeAll()
            scanErrorMessage = nil
            return
        }

        if recentSSIDData != ssidData {
            recentSSIDData = ssidData
            recentCandidatesByBSSID.removeAll()
        }

        if includeScan {
            do {
                let batch = try await wifiService.scanForNetworks(ssidData: ssidData, authorization: auth)
                guard myGeneration == refreshGeneration else { return }
                candidates = mergeRecentCandidates(fresh: batch.candidates, scannedAt: batch.scannedAt)
                lastUpdatedAt = batch.scannedAt
                scanErrorMessage = nil
            } catch {
                guard myGeneration == refreshGeneration else { return }
                scanErrorMessage = error.localizedDescription
            }
        }

        if isHealthMonitoringEnabled, !switchCoordinator.isBusy, pendingSignalWait == nil {
            await runSingleHealthCheck()
        }
    }

    /// 合并最近 2 分钟内同 SSID 扫到过的接入点，防止 DFS 信道（如 64）因单次漏扫从列表中消失
    private func mergeRecentCandidates(fresh: [AccessPointCandidate], scannedAt: Date) -> [AccessPointCandidate] {
        for item in fresh {
            recentCandidatesByBSSID[item.bssid] = (item, scannedAt)
        }
        let expireBefore = scannedAt.addingTimeInterval(-recentCandidateRetentionSeconds)
        recentCandidatesByBSSID = recentCandidatesByBSSID.filter { $0.value.seenAt >= expireBefore }
        return recentCandidatesByBSSID.values.map(\.candidate)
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
                if self.isHealthMonitoringEnabled && !self.switchCoordinator.isBusy && self.pendingSignalWait == nil {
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
            consecutiveHealthFailures = 0
            return
        }

        let result = await healthProbe.probe(interfaceName: interfaceName)
        guard isHealthMonitoringEnabled, !switchCoordinator.isBusy else { return }
        let previousStatus = healthSnapshot.status
        healthSnapshot = result
        if result.status == .abnormal {
            consecutiveHealthFailures += 1
        } else {
            consecutiveHealthFailures = 0
        }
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
        cancelPendingSignalWait()
        unlockAccessPoint()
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
        // 若当前网络正处于锁定守护中，清空密码后同步解除锁定
        if lockedAccessPoint?.ssidData == ssidData {
            unlockAccessPoint()
        }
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

    /// 取消正在进行的限时等待信号占优任务
    public func cancelPendingSignalWait() {
        signalWaitTask?.cancel()
        signalWaitTask = nil
        pendingSignalWait = nil
        forceImmediateFromWait = false
    }

    /// 在等待信号占优期间，用户主动要求不等了、立即执行切换
    public func triggerImmediateFromPendingWait() {
        guard pendingSignalWait != nil else { return }
        forceImmediateFromWait = true
    }

    /// 用户点击某个候选接入点，发起确认弹窗并按需执行单次手动切换或限时等待信号占优切换
    public func initiateSwitch(to candidate: AccessPointCandidate) {
        guard !switchCoordinator.isBusy, pendingSignalWait == nil else { return }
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
            hadSavedPassword: hadSavedPassword,
            waitTimeoutSeconds: waitTimeoutSeconds,
            waitMaxAttempts: waitMaxAttempts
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

        switch confirmation.triggerMode {
        case .immediate:
            let intent = SwitchIntent(
                sourceSnapshot: source,
                targetBSSID: candidate.bssid,
                targetChannel: candidate.channel,
                targetBand: candidate.band
            )
            runSingleSwitchTask(intent: intent, password: confirmation.password)

        case .waitForBetterSignal:
            startSignalWaitSwitch(
                initialSource: source,
                target: candidate,
                password: confirmation.password,
                timeoutSeconds: waitTimeoutSeconds,
                maxAttempts: waitMaxAttempts
            )
        }
    }

    private func runSingleSwitchTask(intent: SwitchIntent, password: String) {
        let previousCandidateCount = candidates.count

        // 关闭面板不取消请求：任务绑定在 AppViewModel / SwitchCoordinator 生命周期内
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.switchCoordinator.executeSwitch(intent: intent, password: password)
            self.logSwitchResultIfPresent(result)
            await self.refreshAfterSwitch(previousCandidateCount: previousCandidateCount)
        }
    }

    /// 限时等待目标信号 >= 当前信号后自动触发切换（受最大时长与最大次数双重约束，随时可取消）
    private func startSignalWaitSwitch(
        initialSource: ConnectionSnapshot,
        target: AccessPointCandidate,
        password: String,
        timeoutSeconds: Int,
        maxAttempts: Int
    ) {
        cancelPendingSignalWait()
        guard let expectedSSIDData = initialSource.ssidData else { return }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        let totalAttempts = max(1, min(maxAttempts, 3))

        pendingSignalWait = PendingSignalWaitState(
            targetBSSID: target.bssid,
            targetChannel: target.channel,
            targetRSSI: target.rssi,
            currentChannel: initialSource.channel,
            currentRSSI: initialSource.rssi,
            remainingSeconds: timeoutSeconds,
            attemptIndex: 1,
            maxAttempts: totalAttempts,
            note: nil
        )

        signalWaitTask = Task { @MainActor [weak self] in
            var secret = password
            defer {
                secret = ""
                self?.pendingSignalWait = nil
                self?.signalWaitTask = nil
                self?.forceImmediateFromWait = false
            }

            var attemptsUsed = 0

            while !Task.isCancelled {
                guard let self else { return }
                let remaining = Int(ceil(deadline.timeIntervalSinceNow))
                if remaining <= 0 || attemptsUsed >= totalAttempts {
                    self.fileLogger.log(
                        category: "wait_switch",
                        event: "timeout_or_limit",
                        details: [
                            "target_bssid": BSSIDFormatter.fullDisplay(target.bssid),
                            "attempts_used": String(attemptsUsed),
                            "max_attempts": String(totalAttempts)
                        ]
                    )
                    return
                }

                self.locationAccess.refreshStatus()
                let auth = self.locationAccess.authorizationState
                guard auth.isAuthorized else { return }

                let snap = await self.wifiService.readCurrentSnapshot(authorization: auth)
                self.currentSnapshot = snap
                guard snap.isFullyReadableConnected, snap.ssidData == expectedSSIDData else {
                    return
                }
                if snap.bssid == target.bssid {
                    // 已经在目标接入点上，直接结束等待
                    return
                }

                var latestTargetCandidate: AccessPointCandidate?
                if let batch = try? await self.wifiService.scanForNetworks(ssidData: expectedSSIDData, authorization: auth) {
                    self.candidates = self.mergeRecentCandidates(fresh: batch.candidates, scannedAt: batch.scannedAt)
                    self.lastUpdatedAt = batch.scannedAt
                    latestTargetCandidate = batch.candidates.first(where: { $0.bssid == target.bssid })
                }

                let currentRSSI = snap.rssi
                let targetRSSI = latestTargetCandidate?.rssi
                let targetChannel = latestTargetCandidate?.channel ?? target.channel
                let nextAttemptIndex = min(attemptsUsed + 1, totalAttempts)

                self.pendingSignalWait = PendingSignalWaitState(
                    targetBSSID: target.bssid,
                    targetChannel: targetChannel,
                    targetRSSI: targetRSSI,
                    currentChannel: snap.channel,
                    currentRSSI: currentRSSI,
                    remainingSeconds: max(0, Int(ceil(deadline.timeIntervalSinceNow))),
                    attemptIndex: nextAttemptIndex,
                    maxAttempts: totalAttempts,
                    note: latestTargetCandidate == nil ? "本轮扫描暂未发现目标信道，继续等待…" : nil
                )

                let signalAdvantage: Bool = {
                    if self.forceImmediateFromWait { return true }
                    guard let tRSSI = targetRSSI, let cRSSI = currentRSSI, cRSSI < 0 else { return false }
                    return tRSSI >= cRSSI
                }()

                if signalAdvantage, let matched = latestTargetCandidate, matched.supports(security: snap.security) {
                    self.forceImmediateFromWait = false
                    attemptsUsed += 1
                    let intent = SwitchIntent(
                        sourceSnapshot: snap,
                        targetBSSID: matched.bssid,
                        targetChannel: matched.channel,
                        targetBand: matched.band
                    )
                    let previousCount = self.candidates.count
                    let result = await self.switchCoordinator.executeSwitch(intent: intent, password: secret)
                    self.logSwitchResultIfPresent(result)
                    await self.refreshAfterSwitch(previousCandidateCount: previousCount)

                    if result?.isSuccess == true || attemptsUsed >= totalAttempts {
                        return
                    }
                    // 若未命中且仍有剩余次数和时间，稍作间隔再观察下一次占优时机
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }

                try? await Task.sleep(for: .milliseconds(2500))
            }
        }
    }

    private func logSwitchResultIfPresent(_ result: SwitchResult?) {
        guard let result else { return }
        fileLogger.log(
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

    private func refreshAfterSwitch(previousCandidateCount: Int) async {
        // 切换结束后做一次只读刷新以更新界面显示（绝不自动重连）
        await refresh(includeScan: true)
        // 刚完成关联时网卡可能尚未扫全其他信道；若此前有多个候选但本次仅扫到 0~1 条，稍后再补扫一次
        if previousCandidateCount > 1, candidates.count <= 1, !switchCoordinator.isBusy {
            try? await Task.sleep(for: .milliseconds(1500))
            if !switchCoordinator.isBusy {
                await refresh(includeScan: true)
            }
        }
    }

    // MARK: - 锁定接入点（方式 A：偏离后等待目标信号 >= 当前信号时自动切回）

    /// 切换指定接入点的锁定状态
    public func toggleLock(for candidate: AccessPointCandidate) {
        if lockedAccessPoint?.targetBSSID == candidate.bssid {
            unlockAccessPoint()
            return
        }
        lockAccessPoint(candidate)
    }

    /// 锁定指定接入点（如当前网络尚未保存钥匙串密码，会先弹出一次安全输入框）
    public func lockAccessPoint(_ candidate: AccessPointCandidate) {
        guard let source = currentSnapshot,
              source.isFullyReadableConnected,
              let ssidData = source.ssidData,
              source.security.isSupportedForManualSwitch,
              candidate.supports(security: source.security) else {
            return
        }

        if !passwordStore.hasPassword(ssidData: ssidData, security: source.security) {
            guard let enteredPassword = confirmationPresenter.requestPasswordForLock(
                networkName: source.ssidDisplayName ?? candidate.ssidDisplayName,
                security: source.security,
                target: candidate
            ) else {
                return
            }
            passwordStore.savePassword(enteredPassword, ssidData: ssidData, security: source.security)
            hasSavedPasswordForCurrentNetwork = true
        }

        cancelPendingSignalWait()
        lastLockAutoSwitchAt = nil
        forceImmediateFromLock = false

        let onTarget = (source.bssid == candidate.bssid)
        lockedAccessPoint = LockedAccessPointState(
            ssidData: ssidData,
            ssidDisplayName: source.ssidDisplayName ?? candidate.ssidDisplayName,
            security: source.security,
            targetBSSID: candidate.bssid,
            targetChannel: candidate.channel,
            isCurrentlyOnTarget: onTarget,
            isPausedOnOtherNetwork: false,
            targetRSSI: candidate.rssi,
            currentChannel: source.channel,
            currentRSSI: source.rssi,
            cooldownRemainingSeconds: 0,
            note: nil
        )

        fileLogger.log(
            category: "lock",
            event: "enabled",
            details: [
                "target_bssid": BSSIDFormatter.fullDisplay(candidate.bssid),
                "target_channel": candidate.channel.map(String.init) ?? "-"
            ]
        )

        if !onTarget {
            startLockGuardLoopIfNeeded()
        } else {
            stopLockGuardLoop()
        }
    }

    /// 解除接入点锁定并停止守护循环
    public func unlockAccessPoint() {
        if let locked = lockedAccessPoint {
            fileLogger.log(
                category: "lock",
                event: "disabled",
                details: [
                    "target_bssid": BSSIDFormatter.fullDisplay(locked.targetBSSID)
                ]
            )
        }
        stopLockGuardLoop()
        lockedAccessPoint = nil
        forceImmediateFromLock = false
        lastLockAutoSwitchAt = nil
    }

    /// 偏离锁定目标期间，用户主动要求不等信号反超、立即切回一次
    public func triggerImmediateLockRecovery() {
        guard let locked = lockedAccessPoint, !locked.isCurrentlyOnTarget, !locked.isPausedOnOtherNetwork else { return }
        forceImmediateFromLock = true
        startLockGuardLoopIfNeeded()
    }

    /// 每次刷新当前连接快照时，同步更新锁定状态并按需拉起或停止方式 A 守护循环
    private func syncLockStateWithSnapshot(_ snapshot: ConnectionSnapshot) {
        guard let locked = lockedAccessPoint else { return }

        // 若切到了其他 Wi-Fi、关闭了 Wi-Fi 或离线，仅暂停守护，绝不乱切
        guard snapshot.isFullyReadableConnected, snapshot.ssidData == locked.ssidData else {
            stopLockGuardLoop()
            lockedAccessPoint = LockedAccessPointState(
                ssidData: locked.ssidData,
                ssidDisplayName: locked.ssidDisplayName,
                security: locked.security,
                targetBSSID: locked.targetBSSID,
                targetChannel: locked.targetChannel,
                isCurrentlyOnTarget: false,
                isPausedOnOtherNetwork: true,
                targetRSSI: locked.targetRSSI,
                currentChannel: snapshot.channel,
                currentRSSI: snapshot.rssi,
                cooldownRemainingSeconds: 0,
                note: "当前未连接原网络，锁定已暂停"
            )
            return
        }

        let onTarget = (snapshot.bssid == locked.targetBSSID)
        lockedAccessPoint = LockedAccessPointState(
            ssidData: locked.ssidData,
            ssidDisplayName: locked.ssidDisplayName,
            security: locked.security,
            targetBSSID: locked.targetBSSID,
            targetChannel: onTarget ? (snapshot.channel ?? locked.targetChannel) : locked.targetChannel,
            isCurrentlyOnTarget: onTarget,
            isPausedOnOtherNetwork: false,
            targetRSSI: onTarget ? snapshot.rssi : locked.targetRSSI,
            currentChannel: snapshot.channel,
            currentRSSI: snapshot.rssi,
            cooldownRemainingSeconds: 0,
            note: nil
        )

        if onTarget {
            // 已回到锁定目标，停止高频扫描，回归安静状态
            stopLockGuardLoop()
        } else {
            // 检测到已偏离锁定目标，启动方式 A 守护：等待目标信号 >= 当前信号时自动切回
            startLockGuardLoopIfNeeded()
        }
    }

    private func startLockGuardLoopIfNeeded() {
        guard lockGuardTask == nil, lockedAccessPoint != nil else { return }
        lockGuardTask = Task { @MainActor [weak self] in
            defer {
                self?.lockGuardTask = nil
                self?.forceImmediateFromLock = false
            }

            while !Task.isCancelled {
                guard let self, let locked = self.lockedAccessPoint else { return }
                if self.switchCoordinator.isBusy || self.pendingSignalWait != nil {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }

                self.locationAccess.refreshStatus()
                let auth = self.locationAccess.authorizationState
                guard auth.isAuthorized else {
                    try? await Task.sleep(for: .seconds(3))
                    continue
                }

                let snap = await self.wifiService.readCurrentSnapshot(authorization: auth)
                self.currentSnapshot = snap

                guard snap.isFullyReadableConnected, snap.ssidData == locked.ssidData else {
                    self.syncLockStateWithSnapshot(snap)
                    return
                }

                if snap.bssid == locked.targetBSSID {
                    self.syncLockStateWithSnapshot(snap)
                    return
                }

                guard let savedPassword = self.passwordStore.loadPassword(
                    ssidData: locked.ssidData,
                    security: locked.security
                ), !savedPassword.isEmpty else {
                    self.unlockAccessPoint()
                    return
                }

                var latestTarget: AccessPointCandidate?
                if let batch = try? await self.wifiService.scanForNetworks(ssidData: locked.ssidData, authorization: auth) {
                    self.candidates = self.mergeRecentCandidates(fresh: batch.candidates, scannedAt: batch.scannedAt)
                    self.lastUpdatedAt = batch.scannedAt
                    latestTarget = batch.candidates.first(where: { $0.bssid == locked.targetBSSID })
                }

                let cooldownRemaining: Int = {
                    guard let last = self.lastLockAutoSwitchAt else { return 0 }
                    let remain = Int(ceil(self.lockAutoSwitchCooldownSeconds - Date().timeIntervalSince(last)))
                    return max(0, remain)
                }()

                let currentRSSI = snap.rssi
                let targetRSSI = latestTarget?.rssi
                let targetChannel = latestTarget?.channel ?? locked.targetChannel

                self.lockedAccessPoint = LockedAccessPointState(
                    ssidData: locked.ssidData,
                    ssidDisplayName: locked.ssidDisplayName,
                    security: locked.security,
                    targetBSSID: locked.targetBSSID,
                    targetChannel: targetChannel,
                    isCurrentlyOnTarget: false,
                    isPausedOnOtherNetwork: false,
                    targetRSSI: targetRSSI,
                    currentChannel: snap.channel,
                    currentRSSI: currentRSSI,
                    cooldownRemainingSeconds: cooldownRemaining,
                    note: latestTarget == nil ? "本轮扫描暂未发现锁定目标，继续观察…" : nil
                )

                let signalReady: Bool = {
                    if self.forceImmediateFromLock { return true }
                    guard cooldownRemaining == 0 else { return false }
                    guard let tRSSI = targetRSSI, let cRSSI = currentRSSI, cRSSI < 0 else { return false }
                    return tRSSI >= cRSSI
                }()

                if signalReady, let matched = latestTarget, matched.supports(security: snap.security) {
                    self.forceImmediateFromLock = false
                    self.lastLockAutoSwitchAt = Date()
                    self.fileLogger.log(
                        category: "lock",
                        event: "auto_recover_triggered",
                        details: [
                            "target_bssid": BSSIDFormatter.fullDisplay(matched.bssid),
                            "target_rssi": String(matched.rssi),
                            "current_rssi": currentRSSI.map(String.init) ?? "-"
                        ]
                    )

                    let intent = SwitchIntent(
                        sourceSnapshot: snap,
                        targetBSSID: matched.bssid,
                        targetChannel: matched.channel,
                        targetBand: matched.band
                    )
                    let previousCount = self.candidates.count
                    let result = await self.switchCoordinator.executeSwitch(intent: intent, password: savedPassword)
                    self.logSwitchResultIfPresent(result)
                    await self.refreshAfterSwitch(previousCandidateCount: previousCount)

                    if result?.isSuccess == true {
                        // 切回成功，退出守护循环
                        return
                    }
                }

                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func stopLockGuardLoop() {
        lockGuardTask?.cancel()
        lockGuardTask = nil
    }

    /// 退出应用
    public func quitApplication() {
        stopHealthMonitoringLoop()
        cancelPendingSignalWait()
        stopLockGuardLoop()
        connectionObserver?.stop()
        NSApp.terminate(nil)
    }
}
