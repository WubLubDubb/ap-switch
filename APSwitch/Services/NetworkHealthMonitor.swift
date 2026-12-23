import Foundation

/// 抽象的网络健康探测服务协议，便于单元测试替换
public protocol NetworkHealthProbing: Sendable {
    func probe(interfaceName: String) async -> NetworkHealthSnapshot
}

/// 轻量级原生网络健康探测实现
/// 参考常见多维探测思路：并发检测网关延迟、Wi-Fi DNS 解析、苹果与百度直连 HTTPS 响应
/// 严格只读，不修改代理/DNS/路由，不触发任何 Wi-Fi 断开或重连
public final class NativeNetworkHealthProbe: NetworkHealthProbing, @unchecked Sendable {
    private let directSession: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // 禁用系统代理，直接测量当前网络链路连通性，避免受本地代理开关干扰
        config.connectionProxyDictionary = [:]
        self.directSession = URLSession(configuration: config)
    }

    public func probe(interfaceName: String) async -> NetworkHealthSnapshot {
        let gatewayIP = await readIPConfigOption(interface: interfaceName, option: "router")
        let dnsIP = await readIPConfigOption(interface: interfaceName, option: "domain_name_server")

        async let gatewayMsTask: Double? = {
            guard let gw = gatewayIP, Self.isValidIPv4(gw) else { return nil }
            return await self.pingGateway(ip: gw)
        }()

        async let dnsTask: Bool? = {
            guard let dns = dnsIP, Self.isValidIPv4(dns) else { return nil }
            return await self.queryDNS(server: dns, domain: "www.baidu.com")
        }()

        async let appleTask: Int? = self.probeHTTPS(urlString: "https://www.apple.com.cn/")
        async let baiduTask: Int? = self.probeHTTPS(urlString: "https://www.baidu.com/")

        let gatewayMs = await gatewayMsTask
        let dnsOK = await dnsTask
        let appleCode = await appleTask
        let baiduCode = await baiduTask

        return NetworkHealthSnapshot.evaluate(
            gatewayLatencyMs: gatewayMs,
            hasGatewayIP: gatewayIP.map(Self.isValidIPv4) ?? false,
            dnsResolved: dnsOK,
            appleStatusCode: appleCode,
            baiduStatusCode: baiduCode,
            checkedAt: Date()
        )
    }

    // MARK: - 各项只读探测

    private func probeHTTPS(urlString: String) async -> Int {
        guard let url = URL(string: urlString) else { return 0 }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 4.0
        do {
            let (_, response) = try await directSession.data(for: request)
            if let http = response as? HTTPURLResponse {
                return http.statusCode
            }
            return 0
        } catch {
            return 0
        }
    }

    private func readIPConfigOption(interface: String, option: String) async -> String? {
        guard let output = await runCommand(
            executable: "/usr/sbin/ipconfig",
            arguments: ["getoption", interface, option],
            timeoutSeconds: 2.0
        ) else {
            return nil
        }
        let firstLine = output
            .split(whereSeparator: \.isNewline)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return firstLine?.isEmpty == false ? firstLine : nil
    }

    private func pingGateway(ip: String) async -> Double? {
        guard let output = await runCommand(
            executable: "/sbin/ping",
            arguments: ["-n", "-c", "1", "-t", "2", ip],
            timeoutSeconds: 3.0
        ) else {
            return nil
        }
        // 解析 ping 输出中的 "time=12.345 ms" 或 "time<1 ms"
        guard let range = output.range(of: #"time[=<]([0-9]+(?:\.[0-9]+)?)"#, options: .regularExpression) else {
            return nil
        }
        let matched = String(output[range])
        let numberPart = matched
            .replacingOccurrences(of: "time=", with: "")
            .replacingOccurrences(of: "time<", with: "")
        return Double(numberPart)
    }

    private func queryDNS(server: String, domain: String) async -> Bool {
        guard let output = await runCommand(
            executable: "/usr/bin/dig",
            arguments: ["+short", "+tries=1", "+time=2", "@\(server)", domain, "A"],
            timeoutSeconds: 3.0
        ) else {
            return false
        }
        let lines = output.split(whereSeparator: \.isNewline)
        return lines.contains { Self.isValidIPv4(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private func runCommand(executable: String, arguments: [String], timeoutSeconds: Double) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )

                do {
                    try process.run()
                    process.waitUntilExit()
                    timeoutWork.cancel()

                    guard process.terminationStatus == 0 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: text)
                } catch {
                    timeoutWork.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let num = Int(part), num >= 0, num <= 255 else { return false }
            return String(num) == part
        }
    }
}
