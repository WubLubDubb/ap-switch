import XCTest
@testable import APSwitch

/// 覆盖 DEVELOPMENT.md 第 8 节全部 12 类核心验收场景的模拟回归测试
@MainActor
final class SwitchCoordinatorTests: XCTestCase {
    private let ssidData = Data("TestOfficeWiFi".utf8)
    private let ssidName = "TestOfficeWiFi"
    private let sourceBSSID = "02:00:00:00:01:a0"
    private let targetBSSID = "02:00:00:00:01:b0"
    private let otherBSSID = "02:00:00:00:01:50"

    private let fastTiming = SwitchTimingConfiguration(
        disassociatePollInterval: .milliseconds(10),
        maxDisassociatePollCount: 5,
        verificationPollInterval: .milliseconds(10),
        verificationMaxSeconds: 15,
        requiredConsecutiveHits: 5,
        underlyingCallTimeout: .milliseconds(80)
    )

    // MARK: - 测试数据构造辅助

    private func makeSnapshot(
        bssid: String?,
        channel: Int? = 157,
        ssidData: Data? = nil,
        ssidName: String? = nil,
        powerOn: Bool = true,
        security: WiFiSecurityKind = .wpaPersonalMixed,
        readability: ConnectionReadability = .connected
    ) -> ConnectionSnapshot {
        let effectiveSSIDData = (readability == .disconnected || readability == .powerOff) ? nil : (ssidData ?? self.ssidData)
        let effectiveSSIDName = (readability == .disconnected || readability == .powerOff) ? nil : (ssidName ?? self.ssidName)
        return ConnectionSnapshot(
            interfaceName: "en0",
            isPowerOn: powerOn,
            ssidData: effectiveSSIDData,
            ssidDisplayName: effectiveSSIDName,
            bssid: bssid,
            channel: channel,
            band: .band5GHz,
            rssi: bssid == nil ? nil : -52,
            security: security,
            readability: readability
        )
    }

    private func makeCandidate(
        bssid: String,
        channel: Int? = 64,
        ssidData: Data? = nil,
        rssi: Int = -55,
        securities: Set<WiFiSecurityKind> = [.wpaPersonalMixed]
    ) -> AccessPointCandidate {
        AccessPointCandidate(
            bssid: bssid,
            ssidData: ssidData ?? self.ssidData,
            ssidDisplayName: ssidName,
            channel: channel,
            band: .band5GHz,
            rssi: rssi,
            supportedSecurities: securities,
            primarySecurity: securities.first ?? .unknown
        )
    }

    // MARK: - 场景 0：标准完整单次切换成功（含验证不复用旧扫描批次）

    func testStandardSuccessfulSwitchCallsDisassociateAndAssociateOnceWithFreshScan() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)
        let targetSnap = makeSnapshot(bssid: targetBSSID, channel: 64)

        let preScanID = UUID()
        let postScanID = UUID()

        // 断开前校验 1 次 + 断开后轮询 1 次即离线 + 关联前最后确认 1 次离线 + 验证 5 次连续命中目标
        service.snapshotQueue = [
            sourceSnap,
            disconnectedSnap,
            disconnectedSnap,
            targetSnap, targetSnap, targetSnap, targetSnap, targetSnap
        ]
        service.scanResultQueue = [
            .success(ScanBatch(scanID: preScanID, ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID, channel: 64)])),
            .success(ScanBatch(scanID: postScanID, ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID, channel: 64)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )

        let intent = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID, targetChannel: 64, targetBand: .band5GHz)
        let result = await coordinator.executeSwitch(intent: intent, password: "demo-password")

        XCTAssertEqual(result?.endReason, .confirmedConnected)
        XCTAssertEqual(result?.didDisassociate, true)
        XCTAssertEqual(result?.didIssueAssociate, true)
        XCTAssertEqual(result?.consecutiveHits, 5)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 1)
        XCTAssertEqual(service.scanCount, 2)

        // 确认关联使用的是断开后复扫的新 scanID，而不是断开前的旧缓存
        let associateEvent = service.callEvents.first {
            if case .associate = $0 { return true }
            return false
        }
        XCTAssertEqual(associateEvent, .associate(scanID: postScanID, targetBSSID: targetBSSID, security: .wpaPersonalMixed))
    }

    // MARK: - 场景 1：无授权、定位被禁用或标识被隐藏

    func testDeniedPermissionOrHiddenIdentifierNeverDisassociates() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)

        let deniedCoordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .denied }
        )
        let intent = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID)
        let deniedResult = await deniedCoordinator.executeSwitch(intent: intent, password: "pwd")

        if case .abortedBeforeDisconnect = deniedResult?.endReason {
            // 符合预期
        } else {
            XCTFail("未授权时应在断开前中止")
        }
        XCTAssertEqual(service.disassociateCount, 0)
        XCTAssertEqual(service.associateCount, 0)

        // 标识被隐藏（identifierUnavailable）同样不得断开
        let hiddenSnap = makeSnapshot(bssid: nil, channel: 157, readability: .identifierUnavailable)
        let authCoordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let hiddenIntent = SwitchIntent(sourceSnapshot: hiddenSnap, targetBSSID: targetBSSID)
        let hiddenResult = await authCoordinator.executeSwitch(intent: hiddenIntent, password: "pwd")
        if case .abortedBeforeDisconnect = hiddenResult?.endReason {
            // 符合预期
        } else {
            XCTFail("标识不可读时应在断开前中止")
        }
        XCTAssertEqual(service.disassociateCount, 0)
        XCTAssertEqual(service.associateCount, 0)
    }

    // MARK: - 场景 2：已在目标、用户取消、空密码、确认期间换网

    func testAlreadyOnTargetEmptyPasswordAndNetworkChangeNeverDisassociate() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )

        // 已在目标
        let sameIntent = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: sourceBSSID)
        let sameResult = await coordinator.executeSwitch(intent: sameIntent, password: "pwd")
        XCTAssertEqual(sameResult?.endReason, .alreadyOnTarget)

        // 空密码 / 取消
        let normalIntent = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID)
        let emptyPwdResult = await coordinator.executeSwitch(intent: normalIntent, password: "")
        XCTAssertEqual(emptyPwdResult?.endReason, .cancelled)
        let nilPwdResult = await coordinator.executeSwitch(intent: normalIntent, password: nil)
        XCTAssertEqual(nilPwdResult?.endReason, .cancelled)

        // 确认期间换网
        service.snapshotQueue = [
            makeSnapshot(bssid: otherBSSID, channel: 44, ssidData: Data("OtherWiFi".utf8), ssidName: "OtherWiFi")
        ]
        let changedResult = await coordinator.executeSwitch(intent: normalIntent, password: "pwd")
        if case .abortedBeforeDisconnect(let detail) = changedResult?.endReason {
            XCTAssertTrue(detail.contains("其他 Wi-Fi"))
        } else {
            XCTFail("确认期间换网应在断开前中止")
        }

        XCTAssertEqual(service.disassociateCount, 0)
        XCTAssertEqual(service.associateCount, 0)
    }

    // MARK: - 场景 3：同名不同安全类型不降级，企业/开放网络拒绝切换

    func testSecurityDowngradeIsBlockedAndEnterpriseIsReadOnly() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157, security: .wpaPersonalMixed)

        // 同名候选仅支持开放网络，与源安全类型不匹配
        service.snapshotQueue = [sourceSnap]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID, securities: [.none])]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )
        if case .abortedBeforeDisconnect(let detail) = result?.endReason {
            XCTAssertTrue(detail.contains("安全类型"))
        } else {
            XCTFail("安全类型不匹配必须阻止降级")
        }
        XCTAssertEqual(service.disassociateCount, 0)
        XCTAssertEqual(service.associateCount, 0)

        // 企业级 802.1X 禁止切换
        let enterpriseSnap = makeSnapshot(bssid: sourceBSSID, channel: 157, security: .enterprise)
        let entResult = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: enterpriseSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )
        if case .abortedBeforeDisconnect(let detail) = entResult?.endReason {
            XCTAssertTrue(detail.contains("802.1X"))
        } else {
            XCTFail("企业级网络首版应只读")
        }
        XCTAssertEqual(service.disassociateCount, 0)
    }

    // MARK: - 场景 4：同 BSSID 改变信道仍识别为同一目标

    func testSameBSSIDWithChangedChannelStillCountsAsTarget() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)
        // 目标 BSSID 信道从 64 变更为 40，依然是同一个目标
        let targetCh40 = makeSnapshot(bssid: targetBSSID, channel: 40)

        service.snapshotQueue = [
            sourceSnap,
            disconnectedSnap,
            disconnectedSnap,
            targetCh40, targetCh40, targetCh40, targetCh40, targetCh40
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID, channel: 64)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID, channel: 40)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID, targetChannel: 64),
            password: "pwd"
        )
        XCTAssertEqual(result?.endReason, .confirmedConnected)
        XCTAssertEqual(result?.finalSnapshot?.channel, 40)
    }

    // MARK: - 场景 5：连续点击两次只执行一个操作

    func testConcurrentSecondSwitchRequestIsIgnored() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)
        let targetSnap = makeSnapshot(bssid: targetBSSID, channel: 64)

        service.disassociateDelay = .milliseconds(40)
        service.snapshotQueue = [
            sourceSnap,
            disconnectedSnap,
            disconnectedSnap,
            targetSnap, targetSnap, targetSnap, targetSnap, targetSnap
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let intent1 = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID)
        let intent2 = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID)

        let task1 = Task { await coordinator.executeSwitch(intent: intent1, password: "pwd") }
        try? await Task.sleep(for: .milliseconds(10))
        let secondResult = await coordinator.executeSwitch(intent: intent2, password: "pwd")
        let firstResult = await task1.value

        XCTAssertNil(secondResult, "并发的第二次请求应被直接忽略")
        XCTAssertEqual(firstResult?.endReason, .confirmedConnected)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 1)
    }

    // MARK: - 场景 6：断开后系统自己连到目标，关联调用为 0

    func testSystemAutoConnectsToTargetAfterDisassociateSkipsAssociate() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let targetSnap = makeSnapshot(bssid: targetBSSID, channel: 64)

        service.snapshotQueue = [
            sourceSnap, // 断开前校验
            targetSnap, // 断开后轮询发现系统已自动连到目标
            targetSnap, targetSnap, targetSnap, targetSnap, targetSnap // 验证连续 5 次
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )

        XCTAssertEqual(result?.endReason, .systemConnectedToTarget)
        XCTAssertEqual(result?.didIssueAssociate, false)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 0)
    }

    // MARK: - 场景 7：断开后系统连到其他网络，不发密码不再次断开

    func testSystemConnectsElsewhereStopsWithoutSendingPassword() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let otherNetSnap = makeSnapshot(bssid: otherBSSID, channel: 44, ssidData: Data("GuestWiFi".utf8), ssidName: "GuestWiFi")

        service.snapshotQueue = [
            sourceSnap,
            otherNetSnap
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )

        XCTAssertEqual(result?.endReason, .systemConnectedElsewhere)
        XCTAssertEqual(result?.finalSnapshot?.bssid, otherBSSID)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 0)
    }

    // MARK: - 场景 8：断开后找不到目标、扫描错误或权限被撤回

    func testMissingTargetOrRevokedPermissionAfterDisassociateDoesNotUseOldCache() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)

        // 8a. 断开后复扫找不到目标
        service.snapshotQueue = [sourceSnap, disconnectedSnap, disconnectedSnap]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: otherBSSID)]))
        ]
        let coordinator1 = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let res1 = await coordinator1.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )
        if case .abortedAfterDisconnect = res1?.endReason {
            XCTAssertEqual(res1?.needsManualRecoveryHint, true)
        } else {
            XCTFail("复扫找不到目标应中止并给出恢复提示")
        }
        XCTAssertEqual(service.associateCount, 0)

        // 8b. 断开后权限被撤回
        let service2 = MockWiFiService()
        var currentAuth: LocationAuthorizationState = .authorized
        service2.snapshotQueue = [
            sourceSnap,
            makeSnapshot(bssid: nil, channel: nil, readability: .locationPermissionRequired(.denied))
        ]
        service2.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]
        service2.onDisassociate = {
            Task { @MainActor in
                currentAuth = .denied
            }
        }
        // 直接使用同步可变状态模拟撤权
        final class AuthBox: @unchecked Sendable { var state: LocationAuthorizationState = .authorized }
        let authBox = AuthBox()
        service2.onDisassociate = { authBox.state = .denied }

        let coordinator2 = SwitchCoordinator(
            wifiService: service2,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { authBox.state }
        )
        let res2 = await coordinator2.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )
        if case .abortedAfterDisconnect = res2?.endReason {
            // 符合预期
        } else {
            XCTFail("断开后撤权不得发起关联")
        }
        XCTAssertEqual(service2.associateCount, 0)
        _ = currentAuth
    }

    // MARK: - 场景 9：接口返回成功但轨迹始终为源 AP，必须报告未命中

    func testAssociateSucceedsButRemainsOnSourceReportsVerificationTimeout() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)

        // 无论观察多少次都停留在源 AP
        service.snapshotQueue = [sourceSnap, disconnectedSnap, disconnectedSnap, sourceSnap]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )

        XCTAssertEqual(result?.endReason, .verificationTimeout)
        XCTAssertEqual(result?.isSuccess, false)
        XCTAssertEqual(result?.finalSnapshot?.bssid, sourceBSSID)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 1)
    }

    // MARK: - 场景 10：目标、目标、未知、目标、目标 → 连续计数归零并继续观察

    func testUnknownSampleResetsConsecutiveStreak() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)
        let targetSnap = makeSnapshot(bssid: targetBSSID, channel: 64)
        let unknownSnap = makeSnapshot(bssid: nil, channel: 64, readability: .identifierUnavailable)

        // 轨迹：目标、目标、未知、目标、目标、目标、目标、目标（直到第 7 秒才凑齐连续 5 次）
        service.snapshotQueue = [
            sourceSnap,
            disconnectedSnap,
            disconnectedSnap,
            targetSnap, targetSnap, unknownSnap, targetSnap, targetSnap, targetSnap, targetSnap, targetSnap
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )

        XCTAssertEqual(result?.endReason, .confirmedConnected)
        XCTAssertEqual(result?.consecutiveHits, 5)
        // 验证至少经过了 7 次验证阶段 sleep（第 0 秒到第 7 秒，因为前 5 秒未能连续命中）
        XCTAssertGreaterThanOrEqual(clock.recordedSleeps.count, 7)
    }

    // MARK: - 场景 11：目标连续 5 次后漫游 → 首次短时成功，不触发重连

    func testRoamAfterFiveConsecutiveHitsDoesNotTriggerReconnect() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)
        let targetSnap = makeSnapshot(bssid: targetBSSID, channel: 64)

        service.snapshotQueue = [
            sourceSnap,
            disconnectedSnap,
            disconnectedSnap,
            targetSnap, targetSnap, targetSnap, targetSnap, targetSnap,
            sourceSnap // 第 6 次之后模拟系统自动漫游回源 AP
        ]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "pwd"
        )

        XCTAssertEqual(result?.endReason, .confirmedConnected)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 1)
        // 后续只读读取看到漫游后的源 AP，绝不触发任何额外断开或关联
        let afterRoam = await service.readCurrentSnapshot(authorization: .authorized)
        XCTAssertEqual(afterRoam.bssid, sourceBSSID)
        XCTAssertEqual(service.disassociateCount, 1)
        XCTAssertEqual(service.associateCount, 1)
    }

    // MARK: - 场景 12：连接异常与底层调用超时卡住

    func testAssociateErrorRecordsCodeAndChecksActualOutcomeWithoutRetry() async {
        let service = MockWiFiService()
        let clock = MockClock()
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)

        service.associateError = WiFiServiceError.underlying(
            SwitchOperationError(stage: "关联目标接入点", domain: "com.apple.wifi.request.error", code: -3905, localizedDescription: "连接超时")
        )
        service.snapshotQueue = [sourceSnap, disconnectedSnap, disconnectedSnap, disconnectedSnap]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: fastTiming,
            authorizationProvider: { .authorized }
        )
        let result = await coordinator.executeSwitch(
            intent: SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID),
            password: "super-secret-password"
        )

        XCTAssertEqual(result?.endReason, .verificationTimeout)
        XCTAssertEqual(result?.associateError?.code, -3905)
        XCTAssertEqual(result?.needsManualRecoveryHint, true)
        XCTAssertEqual(service.associateCount, 1, "报错后绝不循环重试")
        // 确认结果文案不包含密码
        XCTAssertFalse(result?.headline.contains("super-secret-password") ?? false)
        XCTAssertFalse(result?.detailText?.contains("super-secret-password") ?? false)
    }

    func testStuckUnderlyingCallMarksUnconfirmedAndBlocksConcurrentRetry() async {
        let service = MockWiFiService()
        let clock = MockClock()
        clock.realSleepForTimeoutDurations = true
        let sourceSnap = makeSnapshot(bssid: sourceBSSID, channel: 157)
        let disconnectedSnap = makeSnapshot(bssid: nil, channel: nil, readability: .disconnected)

        // 模拟底层 associate 卡住 160ms，超过 60ms 的超时阈值
        service.associateDelay = .milliseconds(160)
        service.snapshotQueue = [sourceSnap, disconnectedSnap, disconnectedSnap, disconnectedSnap]
        service.scanResultQueue = [
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)])),
            .success(ScanBatch(ssidData: ssidData, candidates: [makeCandidate(bssid: targetBSSID)]))
        ]

        let timeoutTiming = SwitchTimingConfiguration(
            disassociatePollInterval: .milliseconds(5),
            maxDisassociatePollCount: 5,
            verificationPollInterval: .milliseconds(5),
            verificationMaxSeconds: 5,
            requiredConsecutiveHits: 5,
            underlyingCallTimeout: .milliseconds(60)
        )

        let coordinator = SwitchCoordinator(
            wifiService: service,
            clock: clock,
            timing: timeoutTiming,
            authorizationProvider: { .authorized }
        )
        let intent = SwitchIntent(sourceSnapshot: sourceSnap, targetBSSID: targetBSSID)

        let task = Task { await coordinator.executeSwitch(intent: intent, password: "pwd") }
        // 等待进入超时状态（awaitingStuckCall），此时仍应保持忙碌并拒绝并发重试
        try? await Task.sleep(for: .milliseconds(95))
        XCTAssertTrue(coordinator.isBusy)
        if case .awaitingStuckCall = coordinator.phase {
            // 符合预期：已标明状态未确认，UI 保持可响应
        } else {
            XCTFail("底层调用超过阈值时应进入 awaitingStuckCall 状态，当前为 \(coordinator.phase)")
        }
        let concurrentAttempt = await coordinator.executeSwitch(intent: intent, password: "pwd")
        XCTAssertNil(concurrentAttempt, "等待卡住的底层调用期间不得允许并发重试")

        let finalResult = await task.value
        if case .operationTimedOut = finalResult?.endReason {
            // 符合预期
        } else {
            XCTFail("超时后应以 operationTimedOut 结束")
        }
        XCTAssertFalse(coordinator.isBusy, "底层调用最终返回后应释放锁")
    }
}
