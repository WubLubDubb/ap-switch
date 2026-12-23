# APSwitch

**简体中文** | [English](README.en.md)

原生 macOS 菜单栏 Wi-Fi 接入点（BSSID）查看、单次手动切换与网络健康监控工具，基于 Swift 6 + SwiftUI + CoreWLAN + CoreLocation 构建。

## 核心特性

- **完全手动触发**：仅在用户明确点击候选接入点、确认风险并输入密码后，执行一次切换流程；后台绝不自动断开、重连或循环重试。
- **可选网络异常监控**：支持每 8 秒只读探测网关延迟、Wi-Fi DNS 解析与直连公网 HTTPS 连通性；**连续 5 次异常**时顶部菜单栏信号塔图标变红警示，避免单次偶发波动打扰（绝不自动切网，可在设置页一键开关）。
- **独立安全钥匙串**：密码默认仅在单次连接调用栈中短暂使用并立即清空；支持在确认弹窗中按需勾选记住当前网络密码（默认关闭，使用应用独立钥匙串条目并绑定 SSID 哈希与安全类型，提供随时「忘记密码」入口），不读写系统网络钥匙串。
- **不修改系统网络配置**：不触碰 VPN、代理、DNS、已存网络优先级或公司管理描述文件，不使用私有 API 或管理员辅助进程。

## 安装与构建

### 环境要求

- macOS 15.0 及以上（已在 macOS 15.3 / Xcode 16.4 / Swift 6.1.2 验证）
- Xcode 16+

### 使用 Xcode 构建

直接双击打开 `APSwitch.xcodeproj`，选择 `APSwitch` scheme 即可运行，或按 `⌘U` 执行单元测试。

### 使用命令行构建与测试

建议使用独立的 `DerivedData` 目录，避免将构建产物写入源码仓库：

```zsh
# 运行全部模拟单元测试（无需断网、无需真实 Wi-Fi 密码）
xcodebuild test \
  -project APSwitch.xcodeproj \
  -scheme APSwitch \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/APSwitch-DerivedData

# 构建 Release 版本 App
xcodebuild build \
  -project APSwitch.xcodeproj \
  -scheme APSwitch \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/APSwitch-DerivedData
```

构建完成后，将应用复制到 `/Applications` 方便日常使用：

```zsh
cp -R /tmp/APSwitch-DerivedData/Build/Products/Release/APSwitch.app /Applications/
open /Applications/APSwitch.app
```

如需开机自动常驻菜单栏，打开 APSwitch 面板左下角 **设置**，直接开启 **开机自动启动**（基于系统原生 `SMAppService`，与「系统设置 → 登录项与扩展」同步）。

### 签名与工程配置说明

- **Bundle ID**：`local.apswitch.APSwitch`
- **应用沙盒**：关闭（`ENABLE_APP_SANDBOX = NO`），因 CoreWLAN 扫描、解除关联、定向关联及定位权限需要非沙盒原生应用环境。
- **代码签名**：默认采用本地 Ad-Hoc 签名（`CODE_SIGN_IDENTITY = "-"`），未在共享工程中硬编码个人开发团队 ID。

## 使用说明

### 1. 首次定位授权

macOS 要求应用获得定位权限后，才允许 CoreWLAN 读取当前和附近的 Wi-Fi SSID 与 BSSID：

1. 启动 `APSwitch.app`，点击顶部菜单栏中的信号塔图标。
2. 点击面板中的 **申请定位权限**，在系统弹窗中允许授权。
3. 如之前拒绝过授权，可点击 **打开定位设置**，在「系统设置 → 隐私与安全性 → 定位服务」中勾选 `APSwitch`。

> 本应用仅用于识别接入点与核实切换结果，不采集或上传经纬度。

### 2. 查看同名接入点与网络健康

- 打开菜单栏面板会立即展示最近一次状态，随后在后台异步刷新。
- 当前已连接的接入点置顶显示，其余同名接入点按 RSSI 降序排列，直接展示完整 BSSID、频段、信道与信号强度，点击单行右侧箭头可查看安全类型。
- 开启 **异常监控** 后，面板会实时显示网关延迟及直连公网状态；一旦检测到网关超时/高延迟（≥ 300 ms）、DNS 异常或公网不可达，顶部菜单栏图标会立刻变红提醒。

### 3. 单次手动切换与「等待信号占优」

1. 点击非当前行的同名接入点，弹出原生确认窗口，显示源/目标完整 BSSID、信道、信号强度与短暂断网风险。
2. 输入当前 Wi-Fi 密码（可选勾选「在 APSwitch 钥匙串中记住此网络密码」，默认关闭），可选择：
   - **立即切换**：立刻执行一次标准切换；
   - **等待信号占优**：在设定的限时窗口内每 2.5 秒对比一次信号，一旦目标 RSSI ≥ 当前 RSSI 自动触发切换（超时或达到最大尝试次数后自动停止，随时可点击 **立即切换** 或 **取消**；限时时长 30~120 秒与最大尝试次数 1~3 次均可在 **设置** 页配置）；
   - **取消**：保持原连接，不发生任何断网。
3. 切换严格按以下阶段执行：
   `断开前二次校验 → 单次解除关联 → 确认离线 → 重新扫描 → 单次定向关联 → 15 秒内连续 5 次命中验证`
4. 同名接入点列表会自动合并保留最近 2 分钟内扫到的候选，避免 5 GHz DFS 信道（如信道 64）因单次被动扫描漏扫而消失；切换期间关闭菜单栏面板不会中断流程，重新打开即可继续查看实时进度。

### 4. 失败恢复

- 若断开后目标消失、扫描出错、系统未连回或 15 秒观察期结束仍处于离线状态，面板会明确提示当前落点，并提供 **打开 Wi-Fi 设置** 与 **重新检查** 按钮。
- 请直接通过 macOS 右上角系统 Wi-Fi 菜单手动连回原网络；本应用不会静默发起第二次关联。

## 卸载方式（痕迹完全可控）

APSwitch 产生的所有本机痕迹仅限于以下明确位置：
- 应用本体：`/Applications/APSwitch.app`
- 7 天自动滚动日志：`~/Library/Logs/APSwitch/`（按天切分 `apswitch-YYYY-MM-DD.jsonl`，仅记录异常、漫游与切换结果，绝不含密码，超过 7 天自动清理）
- 专属钥匙串条目（仅在主动勾选记住密码时存在）：`local.apswitch.APSwitch.wifi-password`
- 开机自启登录项（仅在主动开启时存在）：系统原生 `SMAppService`

**一键彻底卸载**：打开面板左下角 **设置 → 卸载**，确认后会自动关闭开机自启、清空全部专属钥匙串密码、删除 `~/Library/Logs/APSwitch`、清除偏好设置，并将应用本体移入废纸篓后退出。无需回滚任何系统网络配置。

## 已知限制

- 首版支持个人密码型网络（如 WPA/WPA2 个人混合及 WPA2/WPA3 个人模式）；企业级 802.1X、开放网络和未知安全类型仅提供只读展示，禁止切换，且严格阻止同名不同安全类型的降级连接。
- 本工具无法永久锁定某个接入点，也无法阻止企业无线控制器通过 802.11v BTM 引导 Mac 后续再次漫游；若发生漫游，界面仅更新当前落点，不自动重连。
- 在 macOS 15 公开 CoreWLAN API 下，系统内核 `WCLJoinCandidateSelector` 在关联时仍会参考同频段实时 RSSI 排序：当目标接入点信号明显弱于近处其他同频段接入点时，系统可能自动连回信号更强的接入点，APSwitch 会如实报告未命中并展示实际落点。
- 连续 5 次命中仅代表无线层短时接入成功，请另行确认网页或内网业务连通性。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
