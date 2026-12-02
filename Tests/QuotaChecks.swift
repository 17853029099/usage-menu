import Foundation

@main
struct QuotaChecks {
    static func main() throws {
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 22))!
        let usageURL = URL(string: "https://gemini.google.com/usage")!

        // 1. 中文 Gemini 用量页解析（含紧凑日期、干扰标题行）
        let zhText = """
        设置
        用量限额
        查看当前用量和每周限额说明
        当前用量
        已使用 0%
        重置时间：01:06
        每周限额
        已使用 17%
        重置时间：12月 523:06
        """
        guard case .ready(let gemini) = GeminiParser.inspect(text: zhText, url: usageURL, now: now) else {
            preconditionFailure("中文 Gemini 用量页解析失败")
        }
        precondition(gemini.five?.percent(remaining: false, at: now) == "0%")
        precondition(countdown(gemini.five?.reset, now: now) == "3时6分")
        precondition(countdown(gemini.week?.reset, now: now) == "6天1时6分")
        precondition(gemini.week?.percent(remaining: true, at: now) == "83%")

        // 2. 中文 12 小时制 + 剩余百分比 + 相对倒计时格式
        let zhVariant = """
        当前用量
        剩余 75%
        3小时6分钟后重置
        每周限额
        已用 17%
        重置时间：12月5日 下午11:06
        """
        guard case .ready(let zhAlt) = GeminiParser.inspect(text: zhVariant, url: usageURL, now: now) else {
            preconditionFailure("中文变体页面解析失败")
        }
        precondition(zhAlt.five?.used == 25)
        precondition(countdown(zhAlt.five?.reset, now: now) == "3时6分")
        precondition(zhAlt.week?.used == 17 && zhAlt.week?.reset == gemini.week?.reset)

        // 3. 英文 Gemini 用量页解析
        let enText = """
        Usage limits
        Current usage
        20% used
        Resets at 1:06 AM
        Weekly limit
        17% used
        Resets Dec 5 at 11:06 PM
        """
        guard case .ready(let english) = GeminiParser.inspect(text: enText, url: usageURL, now: now) else {
            preconditionFailure("英文 Gemini 用量页解析失败")
        }
        precondition(english.five?.used == 20 && english.week?.reset == gemini.week?.reset)

        let enRelative = """
        5-hour usage
        80% remaining
        Resets in 2h 30m
        Weekly usage
        35.5% used
        Resets Dec 5, 11:06 PM
        """
        guard case .ready(let enRel) = GeminiParser.inspect(text: enRelative, url: usageURL, now: now) else {
            preconditionFailure("英文相对倒计时页面解析失败")
        }
        precondition(enRel.five?.used == 20 && countdown(enRel.five?.reset, now: now) == "2时30分")
        precondition(enRel.week?.used == 35.5 && enRel.week?.reset == gemini.week?.reset)

        // 4. 认证失效、风控跳转与加载中状态识别
        if case .authRequired = GeminiParser.inspect(
            text: "Sign in", url: URL(string: "https://accounts.google.com/v3/signin"), now: now
        ) {} else { preconditionFailure("未识别 accounts.google.com 跳转") }

        if case .authRequired = GeminiParser.inspect(
            text: "Unusual traffic from your computer network", url: usageURL, now: now
        ) {} else { preconditionFailure("未识别异常流量风控提示") }

        if case .authRequired = GeminiParser.inspect(
            text: "Gemini\nSign in", url: usageURL, now: now
        ) {} else { preconditionFailure("未识别未登录页面") }

        if case .loading = GeminiParser.inspect(text: "Gemini\n用量限额\n加载中…", url: usageURL, now: now) {}
        else { preconditionFailure("加载中页面不应误判") }

        // 4.1 路径校验与多账号规范化：仅允许 /usage 与 /u/<n>/usage，拒绝普通聊天页 /app 误读
        precondition(GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/usage")))
        precondition(GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/usage/")))
        precondition(GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/u/0/usage")))
        precondition(GeminiParser.canonicalUsageURL(URL(string: "https://gemini.google.com/u/1/usage/?hl=zh"))?.absoluteString == "https://gemini.google.com/u/1/usage")
        precondition(GeminiParser.canonicalUsageURL(URL(string: "https://gemini.google.com/usage/"))?.absoluteString == "https://gemini.google.com/usage")
        precondition(GeminiParser.canonicalUsageURL(URL(string: "https://gemini.google.com/app/12345")) == nil)
        precondition(!GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/app")))
        precondition(!GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/app/12345")))
        precondition(!GeminiParser.isUsagePageURL(URL(string: "https://gemini.google.com/usage-policy")))

        if case .loading = GeminiParser.inspect(
            text: zhText, url: URL(string: "https://gemini.google.com/app/abc"), now: now
        ) {} else { preconditionFailure("普通聊天页不应被解析为真实额度") }

        // 4.2 双栏完整性标记、连续采样稳定比较与单栏安全合并（保留旧有效栏及其原始观测时间）
        precondition(gemini.hasBothWindows)
        let earlier = now.addingTimeInterval(-900)
        let prevFull = Reading(
            week: try Window(used: 17, reset: now.addingTimeInterval(3600 * 48), observed: earlier),
            five: try Window(used: 5, reset: now.addingTimeInterval(3600 * 3), observed: earlier),
            observed: earlier
        )
        guard case .ready(let singleWindow) = GeminiParser.inspect(
            text: "当前用量\n已使用 10%\n重置时间：01:06", url: usageURL, now: now
        ) else { preconditionFailure("单栏页面应能解析出部分结果") }
        precondition(!singleWindow.hasBothWindows && singleWindow.five?.used == 10 && singleWindow.week == nil)

        // 两次不同时间戳的相同单栏采样应判定为同一配额
        let singleLaterTick = Reading(week: nil, five: try Window(used: 10, reset: singleWindow.five?.reset, observed: now.addingTimeInterval(1)), observed: now.addingTimeInterval(1))
        precondition(singleWindow.hasSameQuota(as: singleLaterTick))

        // 单栏 + 相对倒计时：连续 0.6s 采样及观察期内跨分钟跳字都应判定稳定，而跨周期大幅跳变则判定不同
        let relativeText = "当前用量\n已使用 20%\n3小时后重置"
        guard case .ready(let relSample1) = GeminiParser.inspect(text: relativeText, url: usageURL, now: now),
              case .ready(let relSample2) = GeminiParser.inspect(text: relativeText, url: usageURL, now: now.addingTimeInterval(0.6)),
              case .ready(let relSampleMinTick) = GeminiParser.inspect(text: "当前用量\n已使用 20%\n2小时59分钟后重置", url: usageURL, now: now.addingTimeInterval(1.2)),
              case .ready(let relDifferentPeriod) = GeminiParser.inspect(text: "当前用量\n已使用 20%\n4小时后重置", url: usageURL, now: now.addingTimeInterval(1.2))
        else { preconditionFailure("相对倒计时单栏采样解析失败") }
        precondition(relSample1.hasSameQuota(as: relSample2))
        precondition(relSample2.hasSameQuota(as: relSampleMinTick))
        precondition(!relSample1.hasSameQuota(as: relDifferentPeriod))

        // 本次仅读到 5 小时栏，合并后应保留未过期的旧周栏且维持其原始观测时间 earlier
        let merged = singleWindow.merged(withPrevious: prevFull, at: now)
        precondition(merged.keptFallbackLabel == "周")
        precondition(merged.reading.five?.used == 10 && merged.reading.five?.observed == now)
        precondition(merged.reading.week?.used == 17 && merged.reading.week?.observed == earlier)

        // 若旧周栏已过期（reset <= now），合并时不应继续保留
        let prevExpiredWeek = Reading(
            week: try Window(used: 90, reset: now.addingTimeInterval(-60), observed: earlier),
            five: prevFull.five,
            observed: earlier
        )
        let mergedExpired = singleWindow.merged(withPrevious: prevExpiredWeek, at: now)
        precondition(mergedExpired.keptFallbackLabel == nil && mergedExpired.reading.week == nil)

        // 5. Gemini 低频调度、429 正向抖动（绝不提前）、Retry-After、独立冷却与认证熔断策略
        precondition(parseRetryAfter("120", now: now) == 120)
        precondition(parseRetryAfter("invalid", now: now) == nil)
        let rfcNow = Date(timeIntervalSince1970: 1_795_960_800) // 2026-11-29 14:00:00 GMT
        let rfcLater = parseRetryAfter("Sun, 29 Nov 2026 14:30:00 GMT", now: rfcNow)
        precondition(rfcLater == 1800)

        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 0, failureKind: nil, jitter: 1.0) == 900)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 2, failureKind: .transient, jitter: 1.0) == 1800)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 5, failureKind: .transient, jitter: 1.0) == 3600)

        // 429 冷却：jitter = 0.8 也不允许早于 Retry-After 或 60 分钟基础冷却，且不截断超长 Retry-After
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 1, failureKind: .rateLimited, jitter: 0.8) == 3600)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 1, failureKind: .rateLimited, retryAfter: 5400, jitter: 0.8) == 5400)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 1, failureKind: .rateLimited, retryAfter: 5400, jitter: 1.2) == 6480)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 1, failureKind: .rateLimited, retryAfter: 20000, jitter: 0.8) == 20000)
        precondition(nextGeminiRefreshInterval(base: nil, consecutiveFailures: 1, failureKind: .rateLimited, retryAfter: 5400, jitter: 0.8) == 5400)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 2, failureKind: .rateLimited, jitter: 1.0) == 7200)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 5, failureKind: .rateLimited, jitter: 1.0) == 14400)
        precondition(nextGeminiRefreshInterval(base: 900, consecutiveFailures: 0, failureKind: .authRequired, jitter: 1.0) == nil)
        precondition(nextGeminiRefreshInterval(base: nil, consecutiveFailures: 0, failureKind: nil, jitter: 1.0) == nil)

        // 独立冷却与档位切换隔离：
        // (a) 非限流从 30 分切 15 分直接按 15 分重排
        let switchedTo15 = resolveNextGeminiRefreshDate(now: now, policyBase: 900, consecutiveFailures: 0, failureKind: nil, rateLimitUntil: nil, jitter: 1.0)
        precondition(switchedTo15 == now.addingTimeInterval(900))
        // (b) 限流期切「仅手动」返回 nil，再切回「15 分」仍严格遵守未到期的 rateLimitUntil
        let limitUntil = now.addingTimeInterval(5400)
        precondition(resolveNextGeminiRefreshDate(now: now, policyBase: nil, consecutiveFailures: 1, failureKind: .rateLimited, rateLimitUntil: limitUntil, jitter: 1.0) == nil)
        let backToAuto = resolveNextGeminiRefreshDate(now: now, policyBase: 900, consecutiveFailures: 1, failureKind: nil, rateLimitUntil: limitUntil, jitter: 1.0)
        precondition(backToAuto == limitUntil)

        // (c) 429 冷却持久化：模拟写入后重启读取、尝试缩短冷却不生效、到期后自动清除放行
        let suiteName = "local.mking.usage-menu.tests.\(UUID().uuidString)"
        let testDefaults = UserDefaults(suiteName: suiteName)!
        defer { testDefaults.removePersistentDomain(forName: suiteName) }
        let writerStore = GeminiRateLimitStore(defaults: testDefaults, key: "testRateLimit")
        let recorded = writerStore.record(until: limitUntil, now: now)
        precondition(recorded == limitUntil)
        let shorterAttempt = writerStore.record(until: now.addingTimeInterval(1800), now: now)
        precondition(shorterAttempt == limitUntil)
        let restartedStore = GeminiRateLimitStore(defaults: testDefaults, key: "testRateLimit")
        precondition(restartedStore.activeUntil(now: now.addingTimeInterval(600)) == limitUntil)
        // (d) 回归用例：限流 → 窗口直读（查看用量页点「完成并刷新」）→ 尚未到期的冷却截止时间仍保留，下一次自动调度不提前
        let midCooldown = now.addingTimeInterval(600)
        let keptAfterSnapshot = resolvedRateLimitUntil(
            after: .loginWindowSnapshotSuccess,
            existingUntil: restartedStore.activeUntil(now: midCooldown),
            now: midCooldown
        )
        precondition(keptAfterSnapshot == limitUntil)
        let nextAfterSnapshot = resolveNextGeminiRefreshDate(
            now: midCooldown, policyBase: 900, consecutiveFailures: 1, failureKind: nil,
            rateLimitUntil: keptAfterSnapshot, jitter: 1.0
        )
        precondition(nextAfterSnapshot == limitUntil)
        // (e) 回归用例：关窗没读到额度且会话失效（或未登录/退出登录），仍保留尚未到期的 429 冷却，重登后不提前请求
        let keptAfterUnavailable = resolvedRateLimitUntil(
            after: .sessionUnavailable,
            existingUntil: restartedStore.activeUntil(now: midCooldown),
            now: midCooldown
        )
        precondition(keptAfterUnavailable == limitUntil)
        precondition(restartedStore.activeUntil(now: midCooldown) == limitUntil)
        precondition(resolvedRateLimitUntil(after: .sessionUnavailable, existingUntil: limitUntil, now: limitUntil.addingTimeInterval(1)) == nil)
        // 冷却到期后正常刷新成功则清除冷却
        precondition(resolvedRateLimitUntil(after: .backgroundRefreshSuccess, existingUntil: limitUntil, now: limitUntil.addingTimeInterval(1)) == nil)
        precondition(restartedStore.activeUntil(now: limitUntil.addingTimeInterval(1)) == nil)
        precondition(testDefaults.object(forKey: "testRateLimit") == nil)

        // 6. 倒计时、更新时长与枚举顺序检查
        precondition(countdown(now.addingTimeInterval(3599), now: now) == "59分")
        precondition(countdown(now.addingTimeInterval(3600), now: now) == "1时0分")
        precondition(countdown(now.addingTimeInterval(86399), now: now) == "23时59分")
        precondition(countdown(now.addingTimeInterval(86400), now: now) == "1天0时0分")
        precondition(countdown(now.addingTimeInterval(90060), now: now) == "1天1时1分")
        precondition(countdown(now.addingTimeInterval(0.5), now: now) == "1分")
        precondition(updateAge(since: now, now: now.addingTimeInterval(59)) == "刚刚更新")
        precondition(updateAge(since: now, now: now.addingTimeInterval(60)) == "1 分钟前更新")
        precondition(updateAge(since: now, now: now.addingTimeInterval(3660)) == "61 分钟前更新")
        precondition(countdown(nil, now: now) == "—")
        precondition(Pool.allCases == [.gemini, .agGemini, .codex])
        precondition(Pool.menuOrder(from: []) == Pool.allCases)
        precondition(Pool.menuOrder(from: ["codex", "unknown", "codex", "agGemini"]) == [.codex, .agGemini, .gemini])
        let reordered: [Pool] = [.agGemini, .codex, .gemini]
        precondition(Pool.menuOrder(from: reordered.map(\.rawValue)) == reordered)

        // 7. Codex 与 Antigravity 解析（含多行格式化 JSON + 前置日志兼容）
        let codex = try parseCodex(Data(#"{"result":{"rateLimits":{"primary":{"usedPercent":48,"windowDurationMins":10080},"secondary":null}}}"#.utf8))
        precondition(codex.week?.used == 48 && codex.five == nil)

        let prettyAgy = """
        Loading account...
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "buckets": [
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"}
                  ]
                },
                {
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0}
                  ]
                }
              ]
            }
          }
        }
        """
        let agy = try parseAntigravity(Data(prettyAgy.utf8))
        precondition(agy.week?.used == 100 && agy.five == nil)

        func agyWindows(_ fiveHourFields: String, weekly: Double, weeklyReset: Date? = nil) throws -> Reading {
            let resetField = weeklyReset.map { #","reset_time":"\#(ISO8601DateFormatter().string(from: $0))""# } ?? ""
            let json = """
            {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
              {"id":"gemini-5h","window":"5h",\(fiveHourFields)},
              {"id":"gemini-weekly","window":"weekly","remaining_fraction":\(weekly)\(resetField)}
            ]}]}}}
            """
            return try parseAntigravity(Data(json.utf8))
        }
        for staleFraction in [0.004, 0.46510472893714905] {
            let blocked = try agyWindows(
                #""disabled":true,"remaining_fraction":\#(staleFraction),"reset_time":"2026-12-02T11:00:00Z""#,
                weekly: 0
            )
            precondition(blocked.week?.percent(remaining: true, at: now) == "0%")
            precondition(blocked.five?.percent(remaining: true, at: now) == "0%")
            precondition(blocked.five?.reset == nil)
        }
        let active = try agyWindows(#""disabled":false,"remaining_fraction":0.004"#, weekly: 0.5)
        precondition(active.five?.percent(remaining: true, at: now) == "0%")
        precondition(active.five?.used == 99.6)
        let nearOne = try agyWindows(#""remaining_fraction":0.0099"#, weekly: 0.01)
        precondition(nearOne.five?.percent(remaining: true, at: now) == "0%")
        precondition(nearOne.week?.percent(remaining: true, at: now) == "1%")
        let unknown = try agyWindows(#""remaining_fraction":null"#, weekly: 0.5)
        precondition(unknown.five?.percent(remaining: true, at: now) == "—")

        let weekReset = now.addingTimeInterval(90060)
        for fraction in [0.0, 0.0094] {
            let limited = try agyWindows(#""remaining_fraction":1"#, weekly: fraction, weeklyReset: weekReset)
            precondition(Pool.agGemini.hasExhaustedWeek(limited))
            let summary = Pool.agGemini.menuSummary(for: limited, at: now)
            precondition(summary.fields == ["1天1时1分", "0%"])
            precondition(summary.detail == "距周重置 1天1时1分　周剩余 0%")
            precondition(Pool.agGemini.menuSummary(for: limited, at: weekReset).fields == ["0分", "—"])
            precondition(Pool.gemini.menuSummary(for: limited, at: now).fields == ["100%", "—", "0%"])
            precondition(Pool.codex.menuSummary(for: limited, at: now).fields == ["0%", "1天1时1分"])
        }
        precondition(Pool.agGemini.menuSummary(for: agy, at: now).fields == ["—", "0%"])
        precondition(!Pool.agGemini.hasExhaustedWeek(nearOne))
        precondition(Pool.agGemini.menuSummary(for: nearOne, at: now).fields == ["0%", "—", "1%"])
        precondition(!Pool.agGemini.hasExhaustedWeek(nil))

        // 8. 过期窗口与到期外推预测检查
        let expired = try Window(used: 90, reset: now)
        precondition(expired.percent(remaining: true, at: now) == "—")
        precondition(countdown(now, now: now) == "0分")
        precondition(countdown(now.addingTimeInterval(-60), now: now) == "0分")
        for hours in [5.0, 168.0] {
            let period = hours * 3600
            let end = now.addingTimeInterval(period / 2)
            let window = try Window(used: 30, reset: end)
            precondition(window.projectedRemaining(duration: period, observed: now, now: now.addingTimeInterval(60)) == 40)
            precondition(window.projectedRemaining(duration: period, observed: now, now: end) == nil)
            precondition(window.projectedRemaining(duration: period, observed: end.addingTimeInterval(-period), now: now) == nil)
            let overspending = try Window(used: 70, reset: end)
            precondition(overspending.projectedRemaining(duration: period, observed: now, now: now) == 0)
        }
        do {
            _ = try Window(used: -1, reset: nil)
            preconditionFailure("invalid percentage accepted")
        } catch is QuotaError {}

        print("全部单元测试通过：Gemini 网页解析、风控熔断调度、Codex/Antigravity 兼容与倒计时边界验证成功")
    }
}
