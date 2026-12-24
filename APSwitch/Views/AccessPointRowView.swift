import SwiftUI

/// 单个同名接入点列表行，遵循 macOS 原生控制中心风格的紧凑排布与清晰视觉层级
struct AccessPointRowView: View {
    let candidate: AccessPointCandidate
    let isCurrent: Bool
    let isSelected: Bool
    let isLocked: Bool
    let isSecurityCompatible: Bool
    let isSwitchEnabled: Bool
    let canToggleLock: Bool
    let onSelectSwitch: () -> Void
    let onToggleLock: () -> Void

    @State private var isHovered = false
    @State private var isExpanded = false

    private var canClickToSwitch: Bool {
        !isCurrent && isSecurityCompatible && isSwitchEnabled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                // 左侧当前连接标记
                Group {
                    if isCurrent {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Image(systemName: "circle")
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.system(size: 13))
                .frame(width: 16)

                // BSSID 与频段/安全信息
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(BSSIDFormatter.fullDisplay(candidate.bssid))
                            .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isCurrent {
                            Text("当前")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.14), in: Capsule())
                                .foregroundStyle(.green)
                        } else if !isSecurityCompatible {
                            Text("安全不匹配")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(candidate.band.displayName)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        Text("·")
                            .foregroundStyle(.quaternary)

                        Text(candidate.channel.map { "信道 \($0)" } ?? "信道未知")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                // 信号强度
                HStack(spacing: 4) {
                    Image(systemName: signalSymbolName(for: candidate.rssi))
                        .font(.system(size: 11))
                        .foregroundStyle(signalColor(for: candidate.rssi))
                    Text("\(candidate.rssi) dBm")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                }

                // 锁定 / 解锁按钮
                if canToggleLock {
                    Button {
                        onToggleLock()
                    } label: {
                        Image(systemName: isLocked ? "lock.fill" : "lock.open")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isLocked ? Color.accentColor : Color.secondary.opacity(0.65))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(isLocked ? "解除锁定此接入点" : "锁定此接入点（被自动漫游走后，待信号占优自动切回）")
                }

                // 展开详情按钮
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "收起详情" : "展开查看安全类型")
            }

            if isExpanded {
                HStack {
                    Text("安全类型：\(candidate.primarySecurity.displayName)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.leading, 24)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            if canClickToSwitch {
                onSelectSwitch()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityAddTraits(canClickToSwitch ? .isButton : [])
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.14)
        }
        if isHovered && canClickToSwitch {
            return Color.primary.opacity(0.06)
        }
        if isCurrent {
            return Color.primary.opacity(0.035)
        }
        return Color.clear
    }

    private var accessibilitySummary: String {
        let stateText = isCurrent ? "当前已连接" : (canClickToSwitch ? "可点击切换" : "不可切换")
        let channelText = candidate.channel.map { "信道 \($0)" } ?? "信道未知"
        return "\(BSSIDFormatter.fullDisplay(candidate.bssid))，\(candidate.band.displayName)，\(channelText)，信号 \(candidate.rssi) dBm，\(stateText)"
    }

    private func signalSymbolName(for rssi: Int) -> String {
        if rssi >= -55 {
            return "wifi"
        } else if rssi >= -70 {
            return "wifi"
        } else {
            return "wifi.exclamationmark"
        }
    }

    private func signalColor(for rssi: Int) -> Color {
        if rssi >= -60 {
            return .green
        } else if rssi >= -75 {
            return .orange
        } else {
            return .secondary
        }
    }
}
