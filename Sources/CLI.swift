import Darwin
import Foundation

private func executable(_ name: String, candidates: [String]) throws -> URL {
    let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        .map { "\($0)/\(name)" }
    for path in candidates + paths where FileManager.default.isExecutableFile(atPath: path) {
        return URL(fileURLWithPath: path)
    }
    throw QuotaError("找不到 \(name) 客户端")
}

private func waitUntilStopped(_ task: Process, timeout: TimeInterval) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while task.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    return !task.isRunning
}

private func cleanupProcess(_ task: Process, writer: FileHandle, reader: FileHandle) {
    try? writer.close()
    if task.isRunning {
        if !waitUntilStopped(task, timeout: 0.35) {
            task.terminate()
            if !waitUntilStopped(task, timeout: 0.8) {
                kill(task.processIdentifier, SIGKILL)
            }
        }
    }
    task.waitUntilExit()
    try? reader.close()
}

/// 流式逐行读取交互式子进程（用于长生命周期的 Codex app-server）。
private func queryStream(_ url: URL, _ arguments: [String], input: Data? = nil,
                         handle: (Data, FileHandle) throws -> Data?) throws -> Data {
    let task = Process(), stdin = Pipe(), stdout = Pipe()
    task.executableURL = url
    task.arguments = arguments
    task.currentDirectoryURL = FileManager.default.temporaryDirectory
    task.standardInput = stdin
    task.standardOutput = stdout
    task.standardError = FileHandle.nullDevice
    try task.run()
    let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
    defer { cleanupProcess(task, writer: writer, reader: reader) }

    if let input { try writer.write(contentsOf: input) } else { try writer.close() }
    let deadline = ProcessInfo.processInfo.systemUptime + 45
    var buffer = Data(), bytes = [UInt8](repeating: 0, count: 8192)
    while ProcessInfo.processInfo.systemUptime < deadline {
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 500)
        if ready < 0 && errno != EINTR { throw QuotaError("读取客户端输出失败") }
        guard ready > 0 else { continue }
        let count = read(reader.fileDescriptor, &bytes, bytes.count)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw QuotaError("客户端输出中断") }
        if count > 0 { buffer.append(contentsOf: bytes.prefix(count)) }
        if buffer.count > 2_000_000 { throw QuotaError("客户端响应过大") }
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            if !line.isEmpty, let result = try handle(line, writer) { return result }
        }
        if count == 0 {
            if !buffer.isEmpty, let result = try handle(buffer, writer) { return result }
            throw QuotaError("客户端未返回额度，请检查登录状态")
        }
    }
    throw QuotaError("查询超时，请检查网络或客户端登录状态")
}

/// 完整读取一次性 CLI 命令标准输出直至 EOF（兼容单行与多行格式化 JSON）。
private func runCommandOutput(_ url: URL, _ arguments: [String]) throws -> Data {
    let task = Process(), stdin = Pipe(), stdout = Pipe()
    task.executableURL = url
    task.arguments = arguments
    task.currentDirectoryURL = FileManager.default.temporaryDirectory
    task.standardInput = stdin
    task.standardOutput = stdout
    task.standardError = FileHandle.nullDevice
    try task.run()
    let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
    defer { cleanupProcess(task, writer: writer, reader: reader) }

    try? writer.close()
    let deadline = ProcessInfo.processInfo.systemUptime + 45
    var buffer = Data(), bytes = [UInt8](repeating: 0, count: 8192)
    while ProcessInfo.processInfo.systemUptime < deadline {
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 500)
        if ready < 0 && errno != EINTR { throw QuotaError("读取客户端输出失败") }
        guard ready > 0 else { continue }
        let count = read(reader.fileDescriptor, &bytes, bytes.count)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw QuotaError("客户端输出中断") }
        if count > 0 { buffer.append(contentsOf: bytes.prefix(count)) }
        if buffer.count > 2_000_000 { throw QuotaError("客户端响应过大") }
        if count == 0 {
            guard !buffer.isEmpty else { throw QuotaError("客户端未返回额度，请检查登录状态") }
            return buffer
        }
    }
    throw QuotaError("查询超时，请检查网络或客户端登录状态")
}

private struct CodexResponse: Decodable {
    struct Result: Decodable {
        struct Limits: Decodable {
            struct Rate: Decodable {
                let usedPercent: Double?
                let windowDurationMins: Int?
                let resetsAt: Double?
            }
            let primary: Rate?
            let secondary: Rate?
        }
        let rateLimits: Limits
    }
    let result: Result
}

func codexReading() throws -> Reading {
    let url = try executable("codex", candidates: [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
    ])
    let hello = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"usage_menu","version":"1.0"}}}"#
    let data = try queryStream(url, ["app-server", "--listen", "stdio://"], input: Data((hello + "\n").utf8)) { line, writer in
        // 跳过偶发的非 JSON 启动提示行
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let id = object["id"] as? Int else { return nil }
        if object["error"] != nil { throw QuotaError("Codex 无法读取账户额度，请检查登录状态和网络") }
        if id == 1 {
            let request = #"{"method":"initialized"}"# + "\n" + #"{"id":2,"method":"account/rateLimits/read","params":{}}"# + "\n"
            try writer.write(contentsOf: Data(request.utf8))
        }
        return id == 2 ? line : nil
    }
    return try parseCodex(data)
}

func parseCodex(_ data: Data) throws -> Reading {
    let limits = try JSONDecoder().decode(CodexResponse.self, from: data).result.rateLimits
    var reading = Reading()
    for rate in [limits.primary, limits.secondary].compactMap({ $0 }) {
        let window = try Window(used: rate.usedPercent, reset: rate.resetsAt.map(Date.init(timeIntervalSince1970:)))
        switch rate.windowDurationMins {
        case 300: reading.five = window
        case 10080: reading.week = window
        default: break
        }
    }
    guard reading.week != nil || reading.five != nil else { throw QuotaError("账户未返回周或 5 小时额度") }
    return reading
}

private struct AgyResponse: Decodable {
    struct Command: Decodable {
        struct Payload: Decodable {
            struct Group: Decodable {
                struct Bucket: Decodable {
                    let id: String
                    let window: String
                    let disabled: Bool?
                    let remaining_fraction: Double?
                    let reset_time: String?
                }
                let buckets: [Bucket]
            }
            let groups: [Group]
        }
        let name: String
        let data: Payload
    }
    let status: String
    let command: Command
}

func antigravityReading() throws -> Reading {
    let url = try executable("agy", candidates: [
        NSHomeDirectory() + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"
    ])
    let data = try runCommandOutput(url, ["-p", "/usage", "--output-format", "json", "--print-timeout", "30s"])
    return try parseAntigravity(data)
}

private func extractJSONObject(from data: Data) -> Data? {
    guard let start = data.firstIndex(of: UInt8(ascii: "{")),
          let end = data.lastIndex(of: UInt8(ascii: "}")),
          start <= end else { return nil }
    return Data(data[start...end])
}

func parseAntigravity(_ data: Data) throws -> Reading {
    let decoder = JSONDecoder()
    let reply: AgyResponse
    if let direct = try? decoder.decode(AgyResponse.self, from: data) {
        reply = direct
    } else if let sliced = extractJSONObject(from: data) {
        reply = try decoder.decode(AgyResponse.self, from: sliced)
    } else {
        throw QuotaError("Antigravity 返回内容无法解析")
    }
    guard reply.status == "SUCCESS", reply.command.name == "usage" else {
        throw QuotaError("Antigravity /usage 查询失败")
    }
    var reading = Reading()
    for bucket in reply.command.data.groups.flatMap(\.buckets) {
        guard (bucket.id, bucket.window) == ("gemini-weekly", "weekly") ||
              (bucket.id, bucket.window) == ("gemini-5h", "5h") else { continue }
        // 周额度耗尽时，停用的 5 小时窗口仍可能携带上次的余额和重置时间。
        let disabled = bucket.disabled == true
        let used = disabled ? 100 : bucket.remaining_fraction.map { 100 - $0 * 100 }
        let reset = disabled && bucket.window == "5h" ? nil : isoDate(bucket.reset_time)
        let window = try Window(used: used, reset: reset, displaysSubpercentAsZero: true)
        if bucket.window == "weekly" { reading.week = window }
        else { reading.five = window }
    }
    guard reading.week != nil || reading.five != nil else { throw QuotaError("Antigravity 未返回 Gemini 模型额度") }
    return reading
}
