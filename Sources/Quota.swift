import Foundation

enum Pool: String, CaseIterable, Identifiable {
    case gemini, agGemini, codex
    var id: Self { self }

    static func menuOrder(from saved: [String]) -> [Pool] {
        var order: [Pool] = []
        for pool in saved.compactMap(Pool.init(rawValue:)) + allCases where !order.contains(pool) {
            order.append(pool)
        }
        return order
    }

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .agGemini: return "Antigravity"
        }
    }
}

enum QuotaFailureKind: Equatable {
    case transient
    case rateLimited
    case authRequired
}

struct QuotaError: LocalizedError {
    let message: String
    let kind: QuotaFailureKind
    let retryAfter: TimeInterval?

    var requiresAuth: Bool { kind == .authRequired }

    init(_ message: String, kind: QuotaFailureKind = .transient, retryAfter: TimeInterval? = nil) {
        self.message = message
        self.kind = kind
        self.retryAfter = retryAfter
    }

    var errorDescription: String? { message }
}

struct Window: Equatable {
    let used: Double?
    let reset: Date?
    let observed: Date?
    let displaysSubpercentAsZero: Bool

    init(used: Double?, reset: Date?, observed: Date? = nil, displaysSubpercentAsZero: Bool = false) throws {
        if let used, !used.isFinite || !(0...100).contains(used) {
            throw QuotaError("来源返回了无效百分比")
        }
        self.used = used
        // Some providers encode an unset reset time as the Unix epoch.
        self.reset = reset.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        self.observed = observed
        self.displaysSubpercentAsZero = displaysSubpercentAsZero
    }

    /// 仅比较配额数值与重置时间（忽略观测时间戳；重置时间允许 90 秒容差，
    /// 兼容页面显示相对倒计时如「3 小时后重置」时逐次 0.6s 采样的漂移与跨分钟跳字）。
    func hasSameQuota(as other: Window?) -> Bool {
        guard let other, used == other.used else { return false }
        switch (reset, other.reset) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return abs(lhs.timeIntervalSince(rhs)) <= 90
        default:
            return false
        }
    }

    /// 返回携带明确观测时间的副本（用于单栏部分刷新合并时保留旧栏原始观测时间）。
    func withObserved(_ date: Date) -> Window {
        (try? Window(used: used, reset: reset, observed: observed ?? date, displaysSubpercentAsZero: displaysSubpercentAsZero)) ?? self
    }

    /// 判断历史窗口在当前时刻是否仍有效可保留（未到重置时间；无重置时间则检查不超过最大保鲜时长）。
    func isReusable(at now: Date, fallbackObserved: Date, maxAgeWithoutReset: TimeInterval) -> Bool {
        guard used != nil else { return false }
        if let reset {
            return reset > now
        }
        let sampleTime = observed ?? fallbackObserved
        return now.timeIntervalSince(sampleTime) < maxAgeWithoutReset
    }

    var displayedRemaining: Double? {
        guard let used else { return nil }
        let value = 100 - used
        return displaysSubpercentAsZero && value < 1 ? 0 : value
    }

    func percent(remaining: Bool, at now: Date) -> String {
        guard let value = remaining ? displayedRemaining : used, reset.map({ $0 > now }) ?? true else { return "—" }
        return formatPercent(value)
    }

    func projectedRemaining(duration: TimeInterval, observed: Date, now: Date) -> Double? {
        guard let used, let reset, now < reset else { return nil }
        // Pair the quota with its sample time. A ticking UI must not change the measured rate.
        let elapsed = duration - reset.timeIntervalSince(observed)
        guard elapsed > 0, elapsed < duration else { return nil }
        return max(0, 100 - used * duration / elapsed)
    }
}

extension Pool {
    // 等到下一次读数确认周额度恢复，再展示 5 小时窗口，避免复用旧周期的额度。
    func hasExhaustedWeek(_ reading: Reading?) -> Bool {
        self == .agGemini && reading?.week?.displayedRemaining == 0
    }

    func menuSummary(for reading: Reading?, at now: Date) -> (fields: [String], detail: String) {
        let weekly = reading?.week?.percent(remaining: true, at: now) ?? "—"
        if hasExhaustedWeek(reading) {
            let reset = countdown(reading?.week?.reset, now: now)
            return ([reset, weekly], "距周重置 \(reset)　周剩余 \(weekly)")
        }
        if self == .codex {
            let reset = countdown(reading?.week?.reset, now: now)
            return ([weekly, reset], "周剩余 \(weekly)　距周重置 \(reset)")
        }
        let five = reading?.five?.percent(remaining: true, at: now) ?? "—"
        let reset = countdown(reading?.five?.reset, now: now)
        return ([five, reset, weekly], "5 小时剩余 \(five)　距 5 小时重置 \(reset)　周剩余 \(weekly)")
    }
}

struct Reading {
    var week: Window?
    var five: Window?
    var observed: Date = Date()

    var hasBothWindows: Bool { week != nil && five != nil }

    func hasSameQuota(as other: Reading) -> Bool {
        let sameFive = (five == nil && other.five == nil) || (five?.hasSameQuota(as: other.five) ?? false)
        let sameWeek = (week == nil && other.week == nil) || (week?.hasSameQuota(as: other.week) ?? false)
        return sameFive && sameWeek
    }

    /// 若本次仅刷出单栏，且上次读数中缺失的那一栏仍未过期，则保留旧栏（含其原始观测时间），避免被覆盖成「—」。
    func merged(withPrevious previous: Reading?, at now: Date) -> (reading: Reading, keptFallbackLabel: String?) {
        var result = Reading(
            week: week?.withObserved(observed),
            five: five?.withObserved(observed),
            observed: observed
        )
        guard !result.hasBothWindows, let previous else { return (result, nil) }

        var keptLabel: String?
        if result.five == nil,
           let prevFive = previous.five,
           prevFive.isReusable(at: now, fallbackObserved: previous.observed, maxAgeWithoutReset: 5 * 3600) {
            result.five = prevFive.withObserved(previous.observed)
            keptLabel = "5 小时"
        }
        if result.week == nil,
           let prevWeek = previous.week,
           prevWeek.isReusable(at: now, fallbackObserved: previous.observed, maxAgeWithoutReset: 24 * 3600) {
            result.week = prevWeek.withObserved(previous.observed)
            keptLabel = keptLabel == nil ? "周" : "部分"
        }
        return (result, keptLabel)
    }
}

func formatPercent(_ value: Double) -> String {
    if value > 0 && value < 1 { return "<1%" }
    if value > 99 && value < 100 { return ">99%" }
    return "\(Int(value.rounded()))%"
}

func updateAge(since observed: Date, now: Date) -> String {
    let minutes = Int(now.timeIntervalSince(observed) / 60)
    return minutes < 1 ? "刚刚更新" : "\(minutes) 分钟前更新"
}

func countdown(_ date: Date?, now: Date) -> String {
    guard let date else { return "—" }
    let seconds = max(0, date.timeIntervalSince(now))
    let minutes = Int(ceil(seconds / 60))
    // Rounding a partial minute must not promote the countdown to the next unit early.
    if seconds < 3600 { return "\(min(minutes, 59))分" }
    if seconds < 86400 {
        let withinDay = min(minutes, 1439)
        return "\(withinDay / 60)时\(withinDay % 60)分"
    }
    return "\(minutes / 1440)天\(minutes % 1440 / 60)时\(minutes % 60)分"
}

func isoDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let parser = ISO8601DateFormatter()
    if let date = parser.date(from: value) { return date }
    parser.formatOptions.insert(.withFractionalSeconds)
    return parser.date(from: value)
}

/// 解析 HTTP Retry-After 响应头（支持秒数与 HTTP-date 格式）。
func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
    guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
    }
    if let seconds = Double(raw), seconds.isFinite, seconds > 0 {
        return seconds
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
        formatter.dateFormat = format
        if let target = formatter.date(from: raw) {
            let delta = target.timeIntervalSince(now)
            return delta > 0 ? delta : nil
        }
    }
    return nil
}

enum GeminiRefreshPolicy: String, CaseIterable, Identifiable {
    case minutes15 = "15m"
    case minutes30 = "30m"
    case manual = "manual"

    var id: Self { self }
    var label: String {
        switch self {
        case .minutes15: return "15 分"
        case .minutes30: return "30 分"
        case .manual: return "仅手动"
        }
    }
    var baseInterval: TimeInterval? {
        switch self {
        case .minutes15: return 900
        case .minutes30: return 1800
        case .manual: return nil
        }
    }
}

/// 计算下一次 Gemini 自动刷新间隔：
/// - 认证失效：立即熔断（返回 nil）；
/// - 临时限流（HTTP 429）：只允许正向延后（jitter 下限 1.0），绝不早于 Retry-After 与最小 60 分钟冷却；
/// - 普通临时错误：常规指数退避（上限 60 分钟）并叠加 ±20% 抖动；
/// - 正常刷新：基础间隔附带 ±20% 抖动。
func nextGeminiRefreshInterval(base: TimeInterval?, consecutiveFailures: Int,
                               failureKind: QuotaFailureKind?, retryAfter: TimeInterval? = nil,
                               jitter: Double) -> TimeInterval? {
    guard failureKind != .authRequired else { return nil }
    if failureKind == .rateLimited {
        let escalation = pow(2.0, Double(min(max(consecutiveFailures - 1, 0), 2)))
        let positiveJitter = max(1.0, min(1.2, jitter))
        let baseCooldown = min(14400.0, 3600.0 * escalation) * positiveJitter
        let serverFloor = (retryAfter ?? 0) * positiveJitter
        return max(baseCooldown, serverFloor)
    }
    guard let base, base > 0 else { return nil }
    let clampedJitter = max(0.8, min(1.2, jitter))
    let multiplier = consecutiveFailures > 0 ? pow(2.0, Double(min(consecutiveFailures - 1, 2))) : 1.0
    let backedOff = min(3600.0, base * multiplier)
    return backedOff * clampedJitter
}

/// 将普通刷新计划与独立的 429 冷却截止时间合成最终下一次允许自动刷新的时间点。
/// 仅手动模式返回 nil（不破坏外部独立保存的 rateLimitUntil）。
func resolveNextGeminiRefreshDate(now: Date, policyBase: TimeInterval?,
                                  consecutiveFailures: Int, failureKind: QuotaFailureKind?,
                                  rateLimitUntil: Date?, jitter: Double) -> Date? {
    guard let policyBase, policyBase > 0, failureKind != .authRequired else { return nil }
    let effectiveKind: QuotaFailureKind? = failureKind == .rateLimited ? nil : failureKind
    let ordinaryInterval = nextGeminiRefreshInterval(
        base: policyBase,
        consecutiveFailures: failureKind == .rateLimited ? 0 : consecutiveFailures,
        failureKind: effectiveKind,
        jitter: jitter
    ) ?? policyBase
    let ordinaryDate = now.addingTimeInterval(ordinaryInterval)
    if let rateLimitUntil, rateLimitUntil > ordinaryDate {
        return rateLimitUntil
    }
    return ordinaryDate
}

/// 会影响 429 冷却状态的 Gemini 会话事件。
enum GeminiRateLimitTransition {
    case backgroundRefreshSuccess
    case loginWindowSnapshotSuccess
    case sessionUnavailable
}

/// 统一计算某次事件后仍应保留的 429 冷却截止时间：
/// 尚未到期的 429 冷却绝不因窗口直读、关窗未登录、认证失效或退出登录而提前清除；
/// 仅在时间自然到期或冷却结束后正常后台刷新成功时清除。
func resolvedRateLimitUntil(after event: GeminiRateLimitTransition,
                            existingUntil: Date?,
                            now: Date) -> Date? {
    switch event {
    case .backgroundRefreshSuccess:
        return nil
    case .loginWindowSnapshotSuccess, .sessionUnavailable:
        if let existingUntil, existingUntil > now { return existingUntil }
        return nil
    }
}

/// 持久化保存尚未到期的 HTTP 429 最早允许重试时间，防止重启应用后提前发起请求。
struct GeminiRateLimitStore {
    static let defaultKey = "geminiRateLimitUntil"
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    func activeUntil(now: Date = Date()) -> Date? {
        let raw = defaults.double(forKey: key)
        guard raw > 0 else { return nil }
        let until = Date(timeIntervalSince1970: raw)
        if until > now { return until }
        clear()
        return nil
    }

    @discardableResult
    func record(until target: Date, now: Date = Date()) -> Date? {
        guard target > now else { return activeUntil(now: now) }
        let effective = max(activeUntil(now: now) ?? .distantPast, target)
        defaults.set(effective.timeIntervalSince1970, forKey: key)
        return effective
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}
