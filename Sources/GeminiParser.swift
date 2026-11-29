import Foundation

/// Gemini 官方用量页（gemini.google.com/usage）纯文本解析状态。
enum GeminiPageParseState {
    case ready(Reading)
    case authRequired(String)
    case loading
}

enum GeminiParser {
    private static let fiveHeadings = [
        "当前用量", "当前限额", "5 小时", "5小时", "近期用量",
        "current usage", "5-hour", "5 hour", "short-term"
    ]
    private static let weekHeadings = [
        "每周限额", "每周用量", "本周限额", "本周用量", "周限额",
        "weekly limit", "weekly limits", "weekly usage"
    ]

    /// 仅认可 gemini.google.com 下的 /usage 或 /u/<数字>/usage 路径，避免误读普通聊天页。
    static func isUsagePageURL(_ url: URL?) -> Bool {
        canonicalUsageURL(url) != nil
    }

    /// 规范化合法的 Gemini 用量页 URL（去掉无关 query/fragment 与多余尾斜杠），便于多账号持久化复用。
    static func canonicalUsageURL(_ url: URL?) -> URL? {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "gemini.google.com" else { return nil }
        let normalized = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalized == "usage" {
            return URL(string: "https://gemini.google.com/usage")
        }
        if captures(#"^u/\d+/usage$"#, normalized) != nil {
            return URL(string: "https://gemini.google.com/\(normalized)")
        }
        return nil
    }

    /// 评估当前页面 URL 与纯文本，区分“已渲染完成 / 需要登录或验证 / 仍在加载”。
    static func inspect(text: String, url: URL?, now: Date = Date()) -> GeminiPageParseState {
        if let url {
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()
            if host.contains("accounts.google.") || path.contains("servicelogin") || path.contains("/signin") {
                return .authRequired("请在「用量查看」中登录 Gemini。")
            }
            if path.contains("/sorry") {
                return .authRequired("Google 要求安全验证，已暂停自动刷新，请手动打开页面验证。")
            }
            if !host.isEmpty && host != "gemini.google.com" {
                return .authRequired("Gemini 会话已跳转，请重新登录。")
            }
        }

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // 非 /usage 路径（如普通聊天页 /app）不扫描正文提取额度，仅检测是否需要登录/验证。
        if let url, !isUsagePageURL(url) {
            if let authReason = detectAuthOrBlockReason(lines) {
                return .authRequired(authReason)
            }
            return .loading
        }

        if let reading = parseUsageLines(lines, now: now) {
            return .ready(reading)
        }

        if let authReason = detectAuthOrBlockReason(lines) {
            return .authRequired(authReason)
        }

        return .loading
    }

    /// 从页面文本行中解析 5 小时和每周用量窗口；任意一项成功即返回 Reading。
    static func parseUsageLines(_ lines: [String], now: Date = Date()) -> Reading? {
        let five = extractWindow(lines: lines, headings: fiveHeadings, otherHeadings: weekHeadings, maxHours: 5, now: now)
        let week = extractWindow(lines: lines, headings: weekHeadings, otherHeadings: fiveHeadings, maxHours: 168, now: now)
        guard five != nil || week != nil else { return nil }
        return Reading(week: week, five: five, observed: now)
    }

    private static func matchesHeading(_ line: String, keywords: [String]) -> Bool {
        guard line.count <= 48 else { return false }
        let lower = line.lowercased()
        return keywords.contains { lower.contains($0) }
    }

    private static func extractWindow(lines: [String], headings: [String], otherHeadings: [String],
                                      maxHours: Double, now: Date) -> Window? {
        for index in lines.indices where matchesHeading(lines[index], keywords: headings) {
            let limit = min(lines.count, index + 6)
            var used: Double?
            var reset: Date?
            for cursor in index..<limit {
                let candidate = lines[cursor]
                if cursor > index && matchesHeading(candidate, keywords: otherHeadings) { break }
                if used == nil, let parsedUsed = parseUsedPercent(candidate) {
                    used = parsedUsed
                }
                if reset == nil, let parsedReset = parseResetDate(candidate, observed: now) {
                    // 允许少量服务端/本机时钟偏差（最多 10 分钟）。
                    let delta = parsedReset.timeIntervalSince(now)
                    if delta >= -60 && delta <= maxHours * 3600 + 600 {
                        reset = parsedReset
                    }
                }
            }
            if let used, let window = try? Window(used: used, reset: reset) {
                return window
            }
        }
        return nil
    }

    static func parseUsedPercent(_ text: String) -> Double? {
        // 先匹配“已使用 / used”语义
        let usedPatterns = [
            #"(?:已使用|已用)\s*(\d+(?:\.\d+)?)\s*%"#,
            #"(\d+(?:\.\d+)?)\s*%\s*(?:used|已使用|已用)"#
        ]
        for pattern in usedPatterns {
            if let match = captures(pattern, text), let value = Double(match[0]), (0...100).contains(value) {
                return value
            }
        }
        // 兼容“剩余 / remaining / left”语义并换算为已用百分比
        let remainingPatterns = [
            #"(?:剩余)\s*(\d+(?:\.\d+)?)\s*%"#,
            #"(\d+(?:\.\d+)?)\s*%\s*(?:remaining|left|剩余)"#
        ]
        for pattern in remainingPatterns {
            if let match = captures(pattern, text), let value = Double(match[0]), (0...100).contains(value) {
                return max(0, min(100, 100 - value))
            }
        }
        return nil
    }

    static func parseResetDate(_ text: String, observed: Date) -> Date? {
        // 1. 相对倒计时格式，例如「3小时6分钟后重置」或「Resets in 3 hr 6 min」
        if let relative = parseRelativeReset(text, observed: observed) {
            return relative
        }
        // 2. 绝对时间格式，例如「重置时间：01:06」「重置时间：12月 523:06」「Resets Dec 5 at 11:06 PM」
        return parseAbsoluteReset(text, observed: observed)
    }

    private static func parseRelativeReset(_ text: String, observed: Date) -> Date? {
        let lower = text.lowercased()
        let hasResetCue = lower.contains("重置") || lower.contains("刷新") ||
            lower.contains("reset") || lower.contains("refresh") || lower.contains("renew")
        guard hasResetCue else { return nil }
        // 避免与包含具体时分（如 12:30）的绝对时间冲突
        if captures(#"\d{1,2}:\d{2}"#, text) != nil { return nil }

        let days = captures(#"(\d+)\s*(?:天|d\b|days?)"#, lower).flatMap { Int($0[0]) } ?? 0
        let hours = captures(#"(\d+)\s*(?:小时|时|h\b|hrs?|hours?)"#, lower).flatMap { Int($0[0]) } ?? 0
        let minutes = captures(#"(\d+)\s*(?:分钟|分|m\b|mins?|minutes?)"#, lower).flatMap { Int($0[0]) } ?? 0
        let totalSeconds = days * 86400 + hours * 3600 + minutes * 60
        guard totalSeconds > 0 else { return nil }
        return observed.addingTimeInterval(TimeInterval(totalSeconds))
    }

    private static func parseAbsoluteReset(_ text: String, observed: Date) -> Date? {
        let calendar = Calendar.current
        guard let expression = try? NSRegularExpression(
            pattern: #"(\d{1,2}):(\d{2})\s*(AM|PM)?[\s。.]*$"#,
            options: .caseInsensitive
        ),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let fullRange = Range(match.range, in: text),
              let hourRange = Range(match.range(at: 1), in: text),
              let minuteRange = Range(match.range(at: 2), in: text),
              var hour = Int(text[hourRange]),
              let minute = Int(text[minuteRange]),
              minute < 60 else {
            return nil
        }

        let ampm = Range(match.range(at: 3), in: text).map { String(text[$0]).uppercased() } ?? ""
        if !ampm.isEmpty {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (ampm == "PM" ? 12 : 0)
        }

        var prefix = String(text[..<fullRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        // 处理中文 12 小时制时段（上午/下午/凌晨/晚上/中午）
        if ampm.isEmpty, let periodMatch = captures(#"(上午|下午|凌晨|晚上|中午)\s*$"#, prefix) {
            let period = periodMatch[0]
            if (1...12).contains(hour) {
                switch period {
                case "上午", "凌晨":
                    hour = hour % 12
                case "下午", "晚上":
                    hour = hour % 12 + 12
                case "中午":
                    hour = hour < 11 ? hour + 12 : hour
                default:
                    break
                }
            }
            prefix = prefix.replacingOccurrences(of: #"(上午|下午|凌晨|晚上|中午)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
        }

        guard (0..<24).contains(hour) else { return nil }

        var components = DateComponents()
        var rollover: Calendar.Component? = .day
        let today = calendar.dateComponents([.year, .month, .day], from: observed)

        if let ymd = captures(#"(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*日?\s*$"#, prefix)
            ?? captures(#"(\d{4})[-/](\d{1,2})[-/](\d{1,2})\s*$"#, prefix) {
            components.year = Int(ymd[0])
            components.month = Int(ymd[1])
            components.day = Int(ymd[2])
            rollover = nil
        } else if let md = captures(#"(\d{1,2})\s*月\s*(\d{1,2})\s*日?\s*$"#, prefix) {
            components.month = Int(md[0])
            components.day = Int(md[1])
            rollover = .year
        } else if let eng = captures(#"([A-Za-z]+)\.?\s+(\d{1,2})(?:,?\s*(\d{4}))?(?:,?\s*(?:at\s*)?)?$"#, prefix),
                  let month = monthIndex(eng[0]) {
            components.month = month
            components.day = Int(eng[1])
            if !eng[2].isEmpty {
                components.year = Int(eng[2])
                rollover = nil
            } else {
                rollover = .year
            }
        } else if let engDM = captures(#"(\d{1,2})\s+([A-Za-z]+)\.?(?:,?\s*(\d{4}))?(?:,?\s*(?:at\s*)?)?$"#, prefix),
                  let month = monthIndex(engDM[1]) {
            components.day = Int(engDM[0])
            components.month = month
            if !engDM[2].isEmpty {
                components.year = Int(engDM[2])
                rollover = nil
            } else {
                rollover = .year
            }
        } else if captures(#"(?:明天|tomorrow)(?:\s+at)?\s*$"#, prefix) != nil {
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: observed) else { return nil }
            let nextDay = calendar.dateComponents([.year, .month, .day], from: tomorrow)
            components.year = nextDay.year
            components.month = nextDay.month
            components.day = nextDay.day
            rollover = nil
        } else {
            let normalized = prefix.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":：,，"))).lowercased()
            let allowedPlainPrefixes = [
                "", "重置时间", "刷新时间", "今天", "今日", "重置时间今天", "重置于",
                "resets at", "resets", "resets today at", "refreshes at", "renews at", "today at"
            ]
            guard allowedPlainPrefixes.contains(normalized) else { return nil }
        }

        components.year = components.year ?? today.year
        components.month = components.month ?? today.month
        components.day = components.day ?? today.day
        components.hour = hour
        components.minute = minute

        guard var date = calendar.date(from: components) else { return nil }
        let minuteFloor = calendar.dateInterval(of: .minute, for: observed)?.start ?? observed
        if let rollover, date < minuteFloor {
            guard let next = calendar.date(byAdding: rollover, value: 1, to: date) else { return nil }
            date = next
        }
        return date
    }

    private static func detectAuthOrBlockReason(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "\n").lowercased()

        let verificationPatterns = [
            "verify it's you", "unusual traffic", "验证您的身份", "异常流量", "人机身份验证", "confirm you're not a robot"
        ]
        if verificationPatterns.contains(where: { joined.contains($0) }) {
            return "Google 要求安全验证，已暂停自动刷新，请手动打开页面验证。"
        }

        let permissionPatterns = [
            "does not have permission", "authentication credential",
            "sign in to gemini", "sign in to continue", "use your google account",
            "使用 google 账号登录", "登录以继续", "登录 google 账号"
        ]
        if permissionPatterns.contains(where: { joined.contains($0) }) {
            return "请在「用量查看」中登录 Gemini，或检查该账号权限。"
        }

        // 若页面没有出现“用量限额”相关词，但存在独立的登录按钮文本，视为未登录
        let hasUsageTitle = joined.contains("用量限额") || joined.contains("usage limit")
        let hasSignInButton = lines.contains {
            let lower = $0.lowercased()
            return lower == "登录" || lower == "sign in" || lower == "log in"
        }
        if !hasUsageTitle && hasSignInButton {
            return "请在「用量查看」中登录 Gemini。"
        }

        return nil
    }

    private static func monthIndex(_ token: String) -> Int? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let names = (formatter.monthSymbols ?? []) + (formatter.shortMonthSymbols ?? [])
        guard let index = names.firstIndex(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) else {
            return nil
        }
        return index % 12 + 1
    }

    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        return (1..<match.numberOfRanges).map {
            Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? ""
        }
    }
}
