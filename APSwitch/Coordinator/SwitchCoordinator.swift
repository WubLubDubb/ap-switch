import Foundation
import OSLog

/// 切换流程的时序参数配置（默认值沿用实机验证成功的实验参数）
public struct SwitchTimingConfiguration: Sendable, Equatable {
    /// 断开后轮询间隔（默认 100 毫秒）
    public let disassociatePollInterval: Duration
    /// 断开后最多轮询次数（默认 20 次，约 2 秒）
    public let maxDisassociatePollCount: Int
    /// 验证阶段采样间隔（默认 1 秒）
    public let verificationPollInterval: Duration
    /// 验证阶段最大观察秒数（从第 0 秒到第 15 秒，共 16 次采样）
    public let verificationMaxSeconds: Int
    /// 确认短时成功所需的连续命中次数（默认连续 5 次）
    public let requiredConsecutiveHits: Int
    /// 单次底层框架调用的超时阈值（超时后标明状态未确认并等待其返回再解锁）
    public let underlyingCallTimeout: Duration

    public static let `default` = SwitchTimingConfiguration(
        disassociatePollInterval: .milliseconds(100),
        maxDisassociatePollCount: 20,
        verificationPollInterval: .seconds(1),
        verificationMaxSeconds: 15,
        requiredConsecutiveHits: 5,
        underlyingCallTimeout: .seconds(20)
    )

    public init(
        disassociatePollInterval: Duration,
        maxDisassociatePollCount: Int,
        verificationPollInterval: Duration,
        verificationMaxSeconds: Int,
        requiredConsecutiveHits: Int,
        underlyingCallTimeout: Duration
    ) {
        self.disassociatePollInterval = disassociatePollInterval
        self.maxDisassociatePollCount = maxDisassociatePollCount
        self.verificationPollInterval = verificationPollInterval
        self.verificationMaxSeconds = verificationMaxSeconds
        self.requiredConsecutiveHits = requiredConsecutiveHits
        self.underlyingCallTimeout = underlyingCallTimeout
    }
}

/// 切换状态机核心协调器
/// 严格保证：同一时刻仅允许一个操作；所有路径最多断开一次、关联一次；不保存密码；不自动重试
@MainActor
public final class SwitchCoordinator: ObservableObject {
    @Published public private(set) var phase: SwitchPhase = .idle
    @Published public private(set) var activeIntent: SwitchIntent?
    @Published public private(set) var lastResult: SwitchResult?

    private let wifiService: WiFiService
    private let clock: SwitchClock
    private let authorizationProvider: @MainActor () -> LocationAuthorizationState
    private let timing: SwitchTimingConfiguration

    private var activeOperationID: UUID?
    private let logger = Logger(subsystem: "local.apswitch.APSwitch", category: "SwitchCoordinator")

    public init(
        wifiService: WiFiService,
        clock: SwitchClock = SystemSwitchClock(),
        timing: SwitchTimingConfiguration = .default,
        authorizationProvider: @escaping @MainActor () -> LocationAuthorizationState
    ) {
        self.wifiService = wifiService
        self.clock = clock
        self.timing = timing
        self.authorizationProvider = authorizationProvider
    }

    /// 是否正在执行切换（或正在等待超时的底层调用返回）
    public var isBusy: Bool {
        activeOperationID != nil || phase.isBusy
    }

    /// 发起一次手动切换。若当前已有进行中的操作，则直接返回 nil，不并发执行。
    @discardableResult
    public func executeSwitch(
        intent: SwitchIntent,
        password: String?
    ) async -> SwitchResult? {
        guard !isBusy else { return nil }

        // 密码仅在本次调用栈中短暂持有，退出前清空
        var transientPassword = password ?? ""
        defer { transientPassword = "" }

        let opID = intent.operationID
        activeOperationID = opID
        activeIntent = intent
        defer {
            if activeOperationID == opID {
                activeOperationID = nil
            }
        }

        // 1. 基础前置校验（不涉及任何网络中断）
        let initialAuth = authorizationProvider()
        guard initialAuth.isAuthorized else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: intent.sourceSnapshot,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect(initialAuth.localizedDescription)
            )
        }

        let source = intent.sourceSnapshot
        guard source.isFullyReadableConnected,
              let sourceSSIDData = source.ssidData,
              let sourceBSSID = source.bssid else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: source,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect("当前未处于可识别的已连接状态")
            )
        }

        if let unsupportedReason = source.security.unsupportedSwitchReason {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: source,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect(unsupportedReason)
            )
        }

        if sourceBSSID == intent.targetBSSID {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: source,
                consecutiveHits: 0,
                endReason: .alreadyOnTarget
            )
        }

        guard !transientPassword.isEmpty else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: source,
                consecutiveHits: 0,
                endReason: .cancelled
            )
        }

        // 2. 断开前二次校验（读取最新状态 + 重新扫描确认目标仍存在且安全类型匹配）
        phase = .validatingBeforeDisconnect

        let preAuth = authorizationProvider()
        guard preAuth.isAuthorized else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: nil,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect("定位权限已被撤回")
            )
        }

        let preSnapshot = await wifiService.readCurrentSnapshot(authorization: preAuth)
        if let mismatchReason = validateSourceUnchanged(source: source, latest: preSnapshot) {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: preSnapshot,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect(mismatchReason)
            )
        }

        let preScanOutcome = await runWithTimeout(stageDescription: "断开前校验扫描") {
            try await self.wifiService.scanForNetworks(ssidData: sourceSSIDData, authorization: preAuth)
        }
        switch preScanOutcome {
        case .timedOut:
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .operationTimedOut("断开前校验扫描")
            )
        case .failure(let error):
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: preSnapshot,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect("扫描失败：\(error.localizedDescription)")
            )
        case .success(let preBatch):
            guard let matched = preBatch.candidates.first(where: {
                $0.bssid == intent.targetBSSID && $0.ssidData == sourceSSIDData
            }) else {
                return finish(
                    opID: opID,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: false,
                    didIssueAssociate: false,
                    associateError: nil,
                    finalSnapshot: preSnapshot,
                    consecutiveHits: 0,
                    endReason: .abortedBeforeDisconnect("目标接入点已从扫描列表中消失")
                )
            }
            guard matched.supports(security: source.security) else {
                return finish(
                    opID: opID,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: false,
                    didIssueAssociate: false,
                    associateError: nil,
                    finalSnapshot: preSnapshot,
                    consecutiveHits: 0,
                    endReason: .abortedBeforeDisconnect("目标接入点安全类型与当前网络不匹配，已阻止降级")
                )
            }
        }

        // 3. 单次解除关联（保持网卡开启）
        phase = .disassociating
        let disassocOutcome = await runWithTimeout(stageDescription: "解除当前关联") {
            try await self.wifiService.disassociate()
        }
        switch disassocOutcome {
        case .timedOut:
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .operationTimedOut("解除当前关联")
            )
        case .failure(let error):
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: false,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .abortedBeforeDisconnect("无法断开当前连接：\(error.localizedDescription)")
            )
        case .success:
            break
        }

        // 4. 确认离线：每 100ms 观察一次，最多 20 次（约 2 秒）
        var observedDisconnected = false
        var systemAutoConnectedToTarget = false
        var lastSnapshotAfterDisassoc: ConnectionSnapshot?

        for attempt in 0..<timing.maxDisassociatePollCount {
            if attempt > 0 {
                try? await clock.sleep(for: timing.disassociatePollInterval)
            }
            let pollAuth = authorizationProvider()
            let snap = await wifiService.readCurrentSnapshot(authorization: pollAuth)
            lastSnapshotAfterDisassoc = snap

            // 权限撤回或状态未知，不把空标识误当离线
            guard pollAuth.isAuthorized else {
                return finish(
                    opID: opID,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: true,
                    didIssueAssociate: false,
                    associateError: nil,
                    finalSnapshot: snap,
                    consecutiveHits: 0,
                    endReason: .abortedAfterDisconnect("定位权限已被撤回，无法确认离线状态")
                )
            }
            if !snap.isPowerOn {
                return finish(
                    opID: opID,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: true,
                    didIssueAssociate: false,
                    associateError: nil,
                    finalSnapshot: snap,
                    consecutiveHits: 0,
                    endReason: .abortedAfterDisconnect("Wi-Fi 已关闭")
                )
            }
            if snap.isConfirmedDisconnected {
                observedDisconnected = true
                break
            }
            if snap.isFullyReadableConnected {
                if snap.ssidData == sourceSSIDData && snap.bssid == intent.targetBSSID {
                    // 系统已自行连到目标，跳过复扫与关联，直接进入验证
                    systemAutoConnectedToTarget = true
                    break
                } else if snap.ssidData != sourceSSIDData || snap.bssid != sourceBSSID {
                    // 系统已抢先连到其他 AP 或其他网络，停止并显示落点，不发送密码
                    return finish(
                        opID: opID,
                        targetBSSID: intent.targetBSSID,
                        didDisassociate: true,
                        didIssueAssociate: false,
                        associateError: nil,
                        finalSnapshot: snap,
                        consecutiveHits: 0,
                        endReason: .systemConnectedElsewhere
                    )
                }
            }
        }

        if systemAutoConnectedToTarget {
            return await runVerification(
                opID: opID,
                sourceSSIDData: sourceSSIDData,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil
            )
        }

        guard observedDisconnected else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: lastSnapshotAfterDisassoc,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("等待超时，未能确认连接已解除或当前状态未知")
            )
        }

        // 5. 断开后重新扫描（严禁复用断开前缓存）
        phase = .rescanning
        let rescanAuth = authorizationProvider()
        guard rescanAuth.isAuthorized else {
            let latest = await wifiService.readCurrentSnapshot(authorization: rescanAuth)
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("定位权限已被撤回")
            )
        }

        let rescanOutcome = await runWithTimeout(stageDescription: "断开后重新扫描") {
            try await self.wifiService.scanForNetworks(ssidData: sourceSSIDData, authorization: rescanAuth)
        }
        let freshBatch: ScanBatch
        switch rescanOutcome {
        case .timedOut:
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .operationTimedOut("断开后重新扫描")
            )
        case .failure(let error):
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("重新扫描失败：\(error.localizedDescription)")
            )
        case .success(let batch):
            freshBatch = batch
        }

        guard let freshTarget = freshBatch.candidates.first(where: {
            $0.bssid == intent.targetBSSID && $0.ssidData == sourceSSIDData
        }) else {
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("重新扫描未找到目标接入点")
            )
        }

        guard freshTarget.supports(security: source.security) else {
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("目标接入点安全类型不匹配，已阻止降级")
            )
        }

        // 6. 关联前最后一次状态确认
        let preAssocAuth = authorizationProvider()
        let preAssocSnapshot = await wifiService.readCurrentSnapshot(authorization: preAssocAuth)
        guard preAssocAuth.isAuthorized else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: preAssocSnapshot,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("定位权限已被撤回")
            )
        }
        if !preAssocSnapshot.isPowerOn {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: preAssocSnapshot,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("Wi-Fi 已关闭")
            )
        }
        if preAssocSnapshot.isFullyReadableConnected {
            if preAssocSnapshot.ssidData == sourceSSIDData && preAssocSnapshot.bssid == intent.targetBSSID {
                // 系统在复扫期间已自行连到目标，直接转入验证，不再发送密码
                return await runVerification(
                    opID: opID,
                    sourceSSIDData: sourceSSIDData,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: true,
                    didIssueAssociate: false,
                    associateError: nil
                )
            } else {
                // 系统已抢先连到其他网络或 AP，不发送密码，不再次断开
                return finish(
                    opID: opID,
                    targetBSSID: intent.targetBSSID,
                    didDisassociate: true,
                    didIssueAssociate: false,
                    associateError: nil,
                    finalSnapshot: preAssocSnapshot,
                    consecutiveHits: 0,
                    endReason: .systemConnectedElsewhere
                )
            }
        }
        guard preAssocSnapshot.isConfirmedDisconnected else {
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: false,
                associateError: nil,
                finalSnapshot: preAssocSnapshot,
                consecutiveHits: 0,
                endReason: .abortedAfterDisconnect("当前连接状态未知，未发起关联请求")
            )
        }

        // 7. 单次发起关联（异常仅记录错误域、代码和阶段，不循环重试，立即清空密码）
        phase = .associating
        var capturedAssocError: SwitchOperationError?
        let passwordForCall = transientPassword
        transientPassword = ""

        let assocOutcome = await runWithTimeout(stageDescription: "连接目标接入点") {
            try await self.wifiService.associate(
                scanID: freshBatch.scanID,
                targetBSSID: intent.targetBSSID,
                expectedSSIDData: sourceSSIDData,
                expectedSecurity: source.security,
                password: passwordForCall
            )
        }
        switch assocOutcome {
        case .timedOut:
            let latest = await wifiService.readCurrentSnapshot(authorization: authorizationProvider())
            return finish(
                opID: opID,
                targetBSSID: intent.targetBSSID,
                didDisassociate: true,
                didIssueAssociate: true,
                associateError: nil,
                finalSnapshot: latest,
                consecutiveHits: 0,
                endReason: .operationTimedOut("连接目标接入点")
            )
        case .failure(let error):
            if case let WiFiServiceError.underlying(opErr) = error {
                capturedAssocError = opErr
            } else {
                capturedAssocError = SwitchOperationError(stage: "关联目标接入点", error: error)
            }
        case .success:
            break
        }

        // 8. 无论关联接口是否报错，都继续核对实际落点（0 秒起每秒采样，至第 15 秒）
        return await runVerification(
            opID: opID,
            sourceSSIDData: sourceSSIDData,
            targetBSSID: intent.targetBSSID,
            didDisassociate: true,
            didIssueAssociate: true,
            associateError: capturedAssocError
        )
    }

    // MARK: - 验证循环与内部辅助逻辑

    private func runVerification(
        opID: UUID,
        sourceSSIDData: Data,
        targetBSSID: String,
        didDisassociate: Bool,
        didIssueAssociate: Bool,
        associateError: SwitchOperationError?
    ) async -> SwitchResult {
        var consecutiveHits = 0
        var lastSnapshot: ConnectionSnapshot?

        for second in 0...timing.verificationMaxSeconds {
            if second > 0 {
                try? await clock.sleep(for: timing.verificationPollInterval)
            }

            let auth = authorizationProvider()
            let snapshot = await wifiService.readCurrentSnapshot(authorization: auth)
            lastSnapshot = snapshot

            let isHit = auth.isAuthorized
                && snapshot.isFullyReadableConnected
                && snapshot.ssidData == sourceSSIDData
                && snapshot.bssid == targetBSSID

            if isHit {
                consecutiveHits += 1
            } else {
                consecutiveHits = 0
            }

            phase = .verifying(
                consecutiveHits: consecutiveHits,
                requiredHits: timing.requiredConsecutiveHits,
                elapsedSeconds: second,
                totalSeconds: timing.verificationMaxSeconds
            )

            if consecutiveHits >= timing.requiredConsecutiveHits {
                let reason: SwitchEndReason = didIssueAssociate ? .confirmedConnected : .systemConnectedToTarget
                return finish(
                    opID: opID,
                    targetBSSID: targetBSSID,
                    didDisassociate: didDisassociate,
                    didIssueAssociate: didIssueAssociate,
                    associateError: associateError,
                    finalSnapshot: snapshot,
                    consecutiveHits: consecutiveHits,
                    endReason: reason
                )
            }
        }

        return finish(
            opID: opID,
            targetBSSID: targetBSSID,
            didDisassociate: didDisassociate,
            didIssueAssociate: didIssueAssociate,
            associateError: associateError,
            finalSnapshot: lastSnapshot,
            consecutiveHits: consecutiveHits,
            endReason: .verificationTimeout
        )
    }

    private func validateSourceUnchanged(source: ConnectionSnapshot, latest: ConnectionSnapshot) -> String? {
        guard latest.isPowerOn else {
            return "Wi-Fi 已关闭"
        }
        guard latest.isFullyReadableConnected else {
            return "当前连接已中断或标识不可读"
        }
        if let srcIface = source.interfaceName, let latestIface = latest.interfaceName, srcIface != latestIface {
            return "无线网络接口已变化"
        }
        guard latest.ssidData == source.ssidData else {
            return "确认期间已切换到其他 Wi-Fi 网络"
        }
        guard latest.bssid == source.bssid else {
            return "确认期间已漫游到其他接入点"
        }
        guard latest.security == source.security else {
            return "当前网络安全类型已变化"
        }
        return nil
    }

    private func finish(
        opID: UUID,
        targetBSSID: String,
        didDisassociate: Bool,
        didIssueAssociate: Bool,
        associateError: SwitchOperationError?,
        finalSnapshot: ConnectionSnapshot?,
        consecutiveHits: Int,
        endReason: SwitchEndReason
    ) -> SwitchResult {
        let result = SwitchResult(
            operationID: opID,
            targetBSSID: targetBSSID,
            didDisassociate: didDisassociate,
            didIssueAssociate: didIssueAssociate,
            associateError: associateError,
            finalSnapshot: finalSnapshot,
            consecutiveHits: consecutiveHits,
            endReason: endReason,
            finishedAt: clock.now()
        )
        lastResult = result
        phase = .completed(result)
        logger.notice("切换结束: disassoc=\(didDisassociate, privacy: .public), assoc=\(didIssueAssociate, privacy: .public), hits=\(consecutiveHits, privacy: .public), reason=\(String(describing: endReason), privacy: .public), errCode=\(associateError?.code ?? 0, privacy: .public)")
        return result
    }

    private enum TimeoutOutcome<T: Sendable> {
        case success(T)
        case failure(Error)
        case timedOut
    }

    /// 对单个底层调用施加超时监测：
    /// 若超过阈值仍未返回，立即更新 UI 状态为 `.awaitingStuckCall` 提示用户，并等待底层调用最终返回后再解除锁定
    private func runWithTimeout<T: Sendable>(
        stageDescription: String,
        operation: @escaping @Sendable () async throws -> T
    ) async -> TimeoutOutcome<T> {
        let opTask = Task {
            try await operation()
        }

        let timeoutTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleepForCallTimeout(for: self.timing.underlyingCallTimeout)
                if !Task.isCancelled {
                    self.phase = .awaitingStuckCall(stageDescription: stageDescription)
                }
            } catch {
                // 正常取消
            }
        }

        do {
            let value = try await opTask.value
            let didTimeout = if case .awaitingStuckCall = phase { true } else { false }
            timeoutTask.cancel()
            if didTimeout {
                return .timedOut
            }
            return .success(value)
        } catch {
            let didTimeout = if case .awaitingStuckCall = phase { true } else { false }
            timeoutTask.cancel()
            if didTimeout {
                return .timedOut
            }
            return .failure(error)
        }
    }
}
