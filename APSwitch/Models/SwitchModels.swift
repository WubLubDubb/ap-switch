import Foundation

/// 一次手动切换的意图（不可变值类型，绝不包含密码）
public struct SwitchIntent: Sendable, Equatable {
    public let operationID: UUID
    public let sourceSnapshot: ConnectionSnapshot
    public let targetBSSID: String
    public let targetChannel: Int?
    public let targetBand: WiFiBand

    public init(
        operationID: UUID = UUID(),
        sourceSnapshot: ConnectionSnapshot,
        targetBSSID: String,
        targetChannel: Int? = nil,
        targetBand: WiFiBand = .unknown
    ) {
        self.operationID = operationID
        self.sourceSnapshot = sourceSnapshot
        self.targetBSSID = BSSIDFormatter.normalize(targetBSSID)
        self.targetChannel = targetChannel
        self.targetBand = targetBand
    }
}

/// 手动切换流程的实时阶段
public enum SwitchPhase: Sendable, Equatable {
    case idle
    case validatingBeforeDisconnect
    case disassociating
    case rescanning
    case associating
    case verifying(consecutiveHits: Int, requiredHits: Int, elapsedSeconds: Int, totalSeconds: Int)
    /// 底层调用超出预期等待时间，仍未返回；此时禁止并发发起下一次切换
    case awaitingStuckCall(stageDescription: String)
    case completed(SwitchResult)

    /// 当前是否处于忙碌（不可发起新切换）状态
    public var isBusy: Bool {
        switch self {
        case .idle, .completed:
            return false
        case .validatingBeforeDisconnect, .disassociating, .rescanning, .associating, .verifying, .awaitingStuckCall:
            return true
        }
    }

    /// 供菜单栏面板展示的中文进度文案
    public var statusText: String {
        switch self {
        case .idle:
            return "就绪"
        case .validatingBeforeDisconnect:
            return "正在核验当前连接与目标…"
        case .disassociating:
            return "正在断开当前接入点…"
        case .rescanning:
            return "正在重新扫描同名接入点…"
        case .associating:
            return "正在连接目标接入点…"
        case .verifying(let hits, let required, _, _):
            return "正在验证连接 \(hits)/\(required)"
        case .awaitingStuckCall(let stage):
            return "等待系统接口返回（\(stage)），状态暂未确认…"
        case .completed(let result):
            return result.headline
        }
    }
}

/// 底层框架调用的脱敏错误信息（仅保留错误域、代码与阶段，不含敏感凭据）
public struct SwitchOperationError: Sendable, Equatable {
    public let stage: String
    public let domain: String
    public let code: Int
    public let localizedDescription: String

    public init(stage: String, domain: String, code: Int, localizedDescription: String) {
        self.stage = stage
        self.domain = domain
        self.code = code
        self.localizedDescription = localizedDescription
    }

    public init(stage: String, error: Error) {
        let nsError = error as NSError
        self.stage = stage
        self.domain = nsError.domain
        self.code = nsError.code
        self.localizedDescription = nsError.localizedDescription
    }
}

/// 切换结束原因
public enum SwitchEndReason: Sendable, Equatable {
    /// 已发起定向关联并连续 5 次命中目标
    case confirmedConnected
    /// 未发起关联请求，系统自行连到了目标并连续 5 次命中
    case systemConnectedToTarget
    /// 已经连接到目标接入点，无需切换
    case alreadyOnTarget
    /// 用户取消或密码为空
    case cancelled
    /// 断开前条件变化（如换网、漫游、失权、目标消失、安全类型不支持）
    case abortedBeforeDisconnect(String)
    /// 断开后系统抢先连接到其他接入点或其他网络，已停止并保留当前状态
    case systemConnectedElsewhere
    /// 断开后复扫未找到目标、扫描出错、权限撤回或电源关闭，未发起连接
    case abortedAfterDisconnect(String)
    /// 验证窗口结束仍未达到连续 5 次命中目标
    case verificationTimeout
    /// 底层调用超时未在限定时间内返回（已等待其最终结束或标记未确认）
    case operationTimedOut(String)
}

/// 单次切换的结果记录（不可变值类型，绝不包含密码）
public struct SwitchResult: Sendable, Equatable {
    public let operationID: UUID
    public let targetBSSID: String
    public let didDisassociate: Bool
    public let didIssueAssociate: Bool
    public let associateError: SwitchOperationError?
    public let finalSnapshot: ConnectionSnapshot?
    public let consecutiveHits: Int
    public let endReason: SwitchEndReason
    public let finishedAt: Date

    public init(
        operationID: UUID,
        targetBSSID: String,
        didDisassociate: Bool,
        didIssueAssociate: Bool,
        associateError: SwitchOperationError?,
        finalSnapshot: ConnectionSnapshot?,
        consecutiveHits: Int,
        endReason: SwitchEndReason,
        finishedAt: Date = Date()
    ) {
        self.operationID = operationID
        self.targetBSSID = BSSIDFormatter.normalize(targetBSSID)
        self.didDisassociate = didDisassociate
        self.didIssueAssociate = didIssueAssociate
        self.associateError = associateError
        self.finalSnapshot = finalSnapshot
        self.consecutiveHits = consecutiveHits
        self.endReason = endReason
        self.finishedAt = finishedAt
    }

    /// 是否视为目标短时命中成功
    public var isSuccess: Bool {
        switch endReason {
        case .confirmedConnected, .systemConnectedToTarget:
            return true
        default:
            return false
        }
    }

    /// 结果是否处于离线且需要提示用户手动恢复
    public var needsManualRecoveryHint: Bool {
        guard didDisassociate else { return false }
        if isSuccess { return false }
        if let finalSnapshot, finalSnapshot.isFullyReadableConnected {
            return false
        }
        return true
    }

    /// 主标题摘要（用于界面提示）
    public var headline: String {
        let fullTarget = BSSIDFormatter.fullDisplay(targetBSSID)
        switch endReason {
        case .confirmedConnected:
            if let ch = finalSnapshot?.channel {
                return "已连接 \(fullTarget)，信道 \(ch)"
            }
            return "已连接 \(fullTarget)"
        case .systemConnectedToTarget:
            if let ch = finalSnapshot?.channel {
                return "系统已连接目标 \(fullTarget)，信道 \(ch)"
            }
            return "系统已连接目标 \(fullTarget)"
        case .alreadyOnTarget:
            return "当前已连接该接入点，无需切换"
        case .cancelled:
            return "已取消切换，保持原连接"
        case .abortedBeforeDisconnect(let detail):
            return "未断开连接：\(detail)"
        case .systemConnectedElsewhere:
            if let actualBSSID = finalSnapshot?.bssid {
                let fullActual = BSSIDFormatter.fullDisplay(actualBSSID)
                if let ch = finalSnapshot?.channel {
                    return "系统已连接到其他接入点 \(fullActual)（信道 \(ch)）"
                }
                return "系统已连接到其他接入点 \(fullActual)"
            }
            return "系统已连接到其他网络，已停止切换"
        case .abortedAfterDisconnect(let detail):
            return "断开后未发起连接：\(detail)"
        case .verificationTimeout:
            if let actualBSSID = finalSnapshot?.bssid {
                let fullActual = BSSIDFormatter.fullDisplay(actualBSSID)
                if let ch = finalSnapshot?.channel {
                    return "未稳定命中目标，当前落点 \(fullActual)（信道 \(ch)）"
                }
                return "未稳定命中目标，当前落点 \(fullActual)"
            }
            if finalSnapshot?.readability == .disconnected {
                return "未命中目标，当前处于离线状态"
            }
            return "未稳定命中目标，当前状态未知"
        case .operationTimedOut(let stage):
            return "系统接口调用超时（\(stage)），状态未确认"
        }
    }

    /// 补充说明（包含互联网可用性提醒、接口错误或恢复指引）
    public var detailText: String? {
        var parts: [String] = []
        if isSuccess {
            parts.append("仅代表接入点已连续 5 次命中，请另行确认网页或内网可用性。")
        }
        if let err = associateError {
            parts.append("系统接口返回错误（\(err.domain) #\(err.code)）。")
        }
        if needsManualRecoveryHint {
            parts.append("若当前仍离线，请从 macOS Wi-Fi 菜单手动连回原网络。")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
