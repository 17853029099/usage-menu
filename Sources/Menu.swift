import AppKit
import CoreGraphics
import ServiceManagement
import SwiftUI

enum MenuFontSize: Int {
    case small = 10, medium = 12, large = 15
}

final class Dashboard: ObservableObject {
    @Published var readings: [Pool: Reading] = [:]
    @Published var errors: [Pool: String] = [:]
    @Published var busy: Set<Pool> = []
    @Published var now = Date()
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published private(set) var loginError: String?
    @Published private(set) var hasGeminiSession = false
    @Published private(set) var geminiPausedForAuth = false

    @Published var menuPools: Set<Pool> = {
        let defaults = UserDefaults.standard
        if let saved = defaults.stringArray(forKey: "menuPools") {
            return Set(saved.compactMap(Pool.init(rawValue:)))
        }
        // Keep the display choice from versions that allowed only one pool or all pools.
        if let legacy = defaults.string(forKey: "menuPool"), let pool = Pool(rawValue: legacy) {
            return [pool]
        }
        return Set(Pool.allCases)
    }() {
        didSet {
            UserDefaults.standard.set(Pool.allCases.filter(menuPools.contains).map(\.rawValue), forKey: "menuPools")
            onChange?()
            if shouldAutoRefresh(.gemini), geminiRefreshPolicy != .manual,
               nextGeminiRefreshDate == nil, hasGeminiSession, !geminiPausedForAuth {
                let now = Date()
                if readings[.gemini] == nil {
                    nextGeminiRefreshDate = max(now, activeRateLimitUntil(now: now) ?? .distantPast)
                } else {
                    scheduleNextGeminiRefresh(from: now)
                }
            }
        }
    }
    @Published var menuPoolOrder = Pool.menuOrder(from: UserDefaults.standard.stringArray(forKey: "menuPoolOrder") ?? []) {
        didSet {
            UserDefaults.standard.set(menuPoolOrder.map(\.rawValue), forKey: "menuPoolOrder")
            onChange?()
        }
    }
    @Published var menuFontSize = MenuFontSize(rawValue: UserDefaults.standard.integer(forKey: "menuFontSize")) ?? .medium {
        didSet {
            UserDefaults.standard.set(menuFontSize.rawValue, forKey: "menuFontSize")
            onChange?()
        }
    }
    @Published var geminiRefreshPolicy = GeminiRefreshPolicy(
        rawValue: UserDefaults.standard.string(forKey: "geminiRefreshPolicy") ?? ""
    ) ?? .minutes15 {
        didSet {
            UserDefaults.standard.set(geminiRefreshPolicy.rawValue, forKey: "geminiRefreshPolicy")
            if geminiRefreshPolicy == .manual {
                // 切「仅手动」只取消自动计划，保留独立的 429 冷却截止时间不丢失
                nextGeminiRefreshDate = nil
            } else if hasGeminiSession && !geminiPausedForAuth {
                // 非限流期间从「30 分」切「15 分」直接按新档位重排；若存在 429 冷却则自动不早于冷却截止时间
                scheduleNextGeminiRefresh(from: Date())
            }
        }
    }

    var onChange: (() -> Void)?
    var isUserActiveProvider: (() -> Bool)?

    private let geminiSession = GeminiSession()
    private let rateLimitStore = GeminiRateLimitStore()
    private var nextGeminiRefreshDate: Date?
    /// 独立且持久化保存 HTTP 429 最早允许重试时间，重启或切「仅手动」再切回均不丢失。
    private var geminiRateLimitUntil: Date?
    private var geminiConsecutiveFailures = 0

    init() {
        geminiRateLimitUntil = rateLimitStore.activeUntil(now: Date())
        geminiSession.didCloseLogin = { [weak self] directReading in
            guard let self else { return }
            if let directReading {
                self.hasGeminiSession = true
                self.finish(.gemini, .success(directReading), geminiSuccessEvent: .loginWindowSnapshotSuccess)
                return
            }
            // 仅在本地存在有效 Google 登录 Cookie 时才刷新，避免未登录关窗触发多余请求
            self.geminiSession.hasStoredSession { [weak self] signedIn in
                guard let self else { return }
                let current = Date()
                self.hasGeminiSession = signedIn
                if signedIn {
                    self.geminiPausedForAuth = false
                    self.refreshGemini(userInitiated: true)
                } else {
                    // 未登录时仅暂停刷新并提示登录，保留尚未到期的 429 冷却自然到期
                    self.geminiPausedForAuth = true
                    self.retainRateLimitOnUnavailableSession(now: current)
                    self.nextGeminiRefreshDate = nil
                    self.errors[.gemini] = "请在「用量查看」中登录 Gemini。"
                    self.onChange?()
                }
            }
        }
    }

    private func retainRateLimitOnUnavailableSession(now: Date) {
        if let kept = resolvedRateLimitUntil(
            after: .sessionUnavailable,
            existingUntil: activeRateLimitUntil(now: now),
            now: now
        ) {
            geminiRateLimitUntil = rateLimitStore.record(until: kept, now: now) ?? kept
        } else {
            clearRateLimit()
        }
    }

    private func activeRateLimitUntil(now: Date) -> Date? {
        if let until = geminiRateLimitUntil {
            if until > now { return until }
            clearRateLimit()
            return nil
        }
        if let stored = rateLimitStore.activeUntil(now: now) {
            geminiRateLimitUntil = stored
            return stored
        }
        return nil
    }

    private func clearRateLimit() {
        geminiRateLimitUntil = nil
        rateLimitStore.clear()
    }

    private func rateLimitMessage(until: Date, now: Date) -> String {
        "Gemini 请求暂时受限（HTTP 429），已保留上次读数，约 \(countdown(until, now: now)) 后可重试。"
    }

    func configureLoginItem() {
        refreshLoginStatus()
        let defaults = UserDefaults.standard
        // 仅首次运行默认开启登录自启，后续尊重用户在系统设置中的调整。
        guard !defaults.bool(forKey: "didConfigureLoginItem") else { return }
        if loginStatus == .enabled || loginStatus == .requiresApproval {
            defaults.set(true, forKey: "didConfigureLoginItem")
        } else {
            setLaunchAtLogin(true)
        }
    }

    func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        if status != loginStatus { loginError = nil }
        loginStatus = status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginError = nil
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                } else if service.status != .enabled {
                    try service.register()
                }
            } else if service.status != .notRegistered {
                try service.unregister()
            }
        } catch {
            loginError = "更改登录项失败：" + error.localizedDescription
        }
        loginStatus = service.status
        if loginStatus == .enabled || loginStatus == .requiresApproval || (!enabled && loginStatus == .notRegistered) {
            UserDefaults.standard.set(true, forKey: "didConfigureLoginItem")
        }
    }

    func shouldAutoRefresh(_ pool: Pool) -> Bool {
        menuPools.contains(pool)
    }

    func setMenuVisibility(_ visible: Bool, for pool: Pool) {
        if visible {
            menuPools.insert(pool)
        } else {
            menuPools.remove(pool)
        }
    }

    /// 统一的 Gemini 自动刷新资格检查，确保启动与定时刷新共用完全一致的策略、活跃与 429 冷却判断。
    func canAutoRefreshGeminiNow(at now: Date = Date()) -> Bool {
        geminiRefreshPolicy != .manual
            && hasGeminiSession
            && !geminiPausedForAuth
            && !geminiSession.isLoginWindowOpen
            && shouldAutoRefresh(.gemini)
            && activeRateLimitUntil(now: now) == nil
            && (isUserActiveProvider?() ?? true)
    }

    /// 启动时调用：CLI 池正常刷新；Gemini 先做零网络会话检查，严格遵守策略与持久化 429 冷却期。
    func startInitialRefresh() {
        fetch(.codex, codexReading)
        fetch(.agGemini, antigravityReading)
        geminiSession.hasStoredSession { [weak self] signedIn in
            guard let self else { return }
            let current = Date()
            self.hasGeminiSession = signedIn
            if signedIn {
                self.geminiPausedForAuth = false
                if let until = self.activeRateLimitUntil(now: current) {
                    // 重启后仍在 429 冷却期内：禁止提前请求，非手动模式下排程到冷却结束自动恢复
                    self.errors[.gemini] = self.rateLimitMessage(until: until, now: current)
                    self.nextGeminiRefreshDate = self.geminiRefreshPolicy == .manual ? nil : until
                } else if self.canAutoRefreshGeminiNow(at: current) {
                    self.refreshGemini(userInitiated: false)
                } else if self.geminiRefreshPolicy != .manual {
                    // 启动时锁屏、离开或菜单栏暂未展示 Gemini：记为已到期，待恢复活跃/展示后再刷
                    self.nextGeminiRefreshDate = current
                } else {
                    // 仅手动模式：启动零网络请求，保留右上角「刷新」作为显式触发入口
                    self.nextGeminiRefreshDate = nil
                }
                self.onChange?()
            } else {
                self.geminiPausedForAuth = true
                self.retainRateLimitOnUnavailableSession(now: current)
                self.nextGeminiRefreshDate = nil
                self.errors[.gemini] = "请点击「登录 Gemini」建立独立会话。"
                self.onChange?()
            }
        }
    }

    /// 手动刷新所有额度池（用户显式点击「刷新」按钮）。
    func refreshAllManual() {
        fetch(.codex, codexReading)
        fetch(.agGemini, antigravityReading)
        refreshGemini(userInitiated: true)
    }

    /// 周期刷新官方 CLI 服务（仅刷新当前菜单栏启用展示的 CLI 池）。
    func refreshCLIAuto() {
        if shouldAutoRefresh(.codex) { fetch(.codex, codexReading) }
        if shouldAutoRefresh(.agGemini) { fetch(.agGemini, antigravityReading) }
    }

    /// 检查是否满足 Gemini 自动刷新条件（活跃状态 + 随机到点 + 未熔断 + 未处于 429 冷却期 + 菜单栏可见）。
    func tickGeminiAutoRefresh() {
        let current = Date()
        guard canAutoRefreshGeminiNow(at: current), !busy.contains(.gemini) else { return }

        if let due = nextGeminiRefreshDate {
            guard current >= due else { return }
            refreshGemini(userInitiated: false)
        } else {
            scheduleNextGeminiRefresh(from: current)
        }
    }

    func connectGemini() {
        let current = Date()
        let preferUsagePage = hasGeminiSession && !geminiPausedForAuth
        // 冷却期内禁止点击「查看用量页」直接加载 /usage，避免绕过 429 等待期（未登录/认证失效仍允许打开登录页）
        if preferUsagePage, let until = activeRateLimitUntil(now: current) {
            errors[.gemini] = rateLimitMessage(until: until, now: current)
            onChange?()
            return
        }
        geminiSession.showLogin(preferUsagePage: preferUsagePage)
    }

    func signOutGemini() {
        geminiSession.signOut { [weak self] in
            guard let self else { return }
            self.hasGeminiSession = false
            self.geminiPausedForAuth = true
            self.geminiConsecutiveFailures = 0
            // 退出登录不提前清除尚未到期的 429 冷却，避免登出后立刻重登同账号绕过等待期
            self.retainRateLimitOnUnavailableSession(now: Date())
            self.nextGeminiRefreshDate = nil
            self.readings[.gemini] = nil
            self.errors[.gemini] = "已退出 Gemini 会话。"
            self.busy.remove(.gemini)
            self.onChange?()
        }
    }

    private func refreshGemini(userInitiated: Bool) {
        if !userInitiated && geminiSession.isLoginWindowOpen { return }
        let current = Date()
        // 统一入口拦截未到期的 HTTP 429 冷却，确保手动点击「刷新」与自动调度都遵守服务器等待要求
        if let until = activeRateLimitUntil(now: current) {
            errors[.gemini] = rateLimitMessage(until: until, now: current)
            if geminiRefreshPolicy != .manual {
                nextGeminiRefreshDate = until
            }
            onChange?()
            return
        }
        guard busy.insert(.gemini).inserted else { return }
        geminiSession.refresh { [weak self] result in
            self?.finish(.gemini, result)
        }
    }

    private func fetch(_ pool: Pool, _ operation: @escaping () throws -> Reading) {
        guard busy.insert(pool).inserted else { return }
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try operation() }
            DispatchQueue.main.async { self.finish(pool, result) }
        }
    }

    private func scheduleNextGeminiRefresh(from date: Date, failureKind: QuotaFailureKind? = nil) {
        let jitter = Double.random(in: 0.8...1.2)
        nextGeminiRefreshDate = resolveNextGeminiRefreshDate(
            now: date,
            policyBase: geminiRefreshPolicy.baseInterval,
            consecutiveFailures: geminiConsecutiveFailures,
            failureKind: failureKind,
            rateLimitUntil: activeRateLimitUntil(now: date),
            jitter: jitter
        )
    }

    private func finish(_ pool: Pool, _ result: Result<Reading, Error>,
                        geminiSuccessEvent: GeminiRateLimitTransition = .backgroundRefreshSuccess) {
        let finishedAt = Date()
        now = finishedAt
        switch result {
        case .success(let reading):
            if pool == .gemini {
                let (merged, keptFallbackLabel) = reading.merged(withPrevious: readings[.gemini], at: finishedAt)
                readings[.gemini] = merged
                hasGeminiSession = true
                geminiPausedForAuth = false
                if let remainingLimit = resolvedRateLimitUntil(
                    after: geminiSuccessEvent,
                    existingUntil: activeRateLimitUntil(now: finishedAt),
                    now: finishedAt
                ) {
                    geminiRateLimitUntil = rateLimitStore.record(until: remainingLimit, now: finishedAt) ?? remainingLimit
                    errors[.gemini] = rateLimitMessage(until: remainingLimit, now: finishedAt)
                } else {
                    geminiConsecutiveFailures = 0
                    clearRateLimit()
                    errors[.gemini] = keptFallbackLabel.map { "本次仅更新到部分额度，\($0)额度暂保留上次有效读数。" }
                }
                scheduleNextGeminiRefresh(from: finishedAt)
            } else {
                readings[pool] = reading
                errors[pool] = nil
            }
        case .failure(let error):
            errors[pool] = error.localizedDescription
            if pool == .gemini {
                let quotaError = error as? QuotaError
                let kind = quotaError?.kind ?? .transient
                switch kind {
                case .authRequired:
                    // 明确认证失效或安全验证拦截：清空旧读数并熔断自动刷新，但仍保留尚未到期的 429 冷却
                    readings[pool] = nil
                    hasGeminiSession = false
                    geminiPausedForAuth = true
                    geminiConsecutiveFailures = 0
                    retainRateLimitOnUnavailableSession(now: finishedAt)
                    nextGeminiRefreshDate = nil
                case .rateLimited:
                    // HTTP 429 临时限流：保留上次有效读数与登录态，持久化保存最早可重试时间
                    geminiPausedForAuth = false
                    geminiConsecutiveFailures += 1
                    let cooldown = nextGeminiRefreshInterval(
                        base: geminiRefreshPolicy.baseInterval,
                        consecutiveFailures: geminiConsecutiveFailures,
                        failureKind: .rateLimited,
                        retryAfter: quotaError?.retryAfter,
                        jitter: Double.random(in: 1.0...1.2)
                    ) ?? 3600
                    let targetUntil = finishedAt.addingTimeInterval(cooldown)
                    let savedUntil = rateLimitStore.record(until: targetUntil, now: finishedAt) ?? targetUntil
                    geminiRateLimitUntil = savedUntil
                    errors[.gemini] = rateLimitMessage(until: savedUntil, now: finishedAt)
                    scheduleNextGeminiRefresh(from: finishedAt, failureKind: .rateLimited)
                case .transient:
                    // 临时网络超时或服务端 5xx：保留上次有效读数并执行常规指数退避（不突破 429 冷却期）
                    geminiConsecutiveFailures += 1
                    scheduleNextGeminiRefresh(from: finishedAt, failureKind: .transient)
                }
            }
        }
        busy.remove(pool)
        onChange?()
    }
}

private extension Pool {
    var iconName: String {
        switch self {
        case .gemini: return "ProviderIcon-gemini"
        case .agGemini: return "ProviderIcon-antigravity"
        case .codex: return "ProviderIcon-codex"
        }
    }

    var logo: NSImage {
        NSImage(named: iconName) ?? NSImage(size: NSSize(width: 17, height: 17))
    }
}

private struct Meter: View {
    let label: String
    let window: Window?
    let windowHours: Int
    let observed: Date?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).foregroundStyle(.secondary)
                Spacer()
                Text(window?.percent(remaining: true, at: now) ?? "—")
                    .font(.system(size: 19, weight: .semibold).monospacedDigit())
            }
            GeometryReader { geometry in
                let used = window?.used
                let valid = window?.reset.map { $0 > now } ?? true
                let value = valid ? used.map { 100 - $0 } ?? 0 : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.18))
                    Capsule().fill(Color.accentColor)
                        .frame(width: geometry.size.width * CGFloat(value / 100))
                }
            }.frame(height: 4).accessibilityHidden(true)
            Text("距重置　" + countdown(window?.reset, now: now))
                .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let forecast = observed.flatMap { window?.projectedRemaining(duration: Double(windowHours) * 3600, observed: $0, now: now) }
            Text("到期预计剩余　" + (forecast.map(formatPercent) ?? "—"))
                .monospacedDigit()
                .help("按本周期截至上次读取时的平均消耗速度，估算重置前剩余的额度。")
        }.accessibilityElement(children: .combine)
    }
}

private struct Panel: View {
    private static var versionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        return "v\(short)"
    }
    private static var versionDetail: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "版本 \(short) (\(build))"
    }
    @ObservedObject var model: Dashboard
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("用量查看").font(.system(size: 21, weight: .bold))
                Text(Self.versionLabel)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(Self.versionDetail)
                Spacer()
                Button { model.refreshAllManual() } label: {
                    Label(model.busy.isEmpty ? "刷新" : "刷新中", systemImage: "arrow.clockwise")
                }.disabled(!model.busy.isEmpty)
            }
            ForEach(model.menuPoolOrder) { pool in
                Divider()
                let reading = model.readings[pool]
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(nsImage: pool.logo).renderingMode(.template).resizable().frame(width: 17, height: 17)
                            .accessibilityHidden(true)
                        Text(pool.title).font(.system(size: 16, weight: .semibold))
                        if pool == .gemini {
                            Button(model.hasGeminiSession && !model.geminiPausedForAuth ? "查看用量页" : "登录 Gemini") {
                                model.connectGemini()
                            }.disabled(model.busy.contains(.gemini))
                            if model.hasGeminiSession {
                                Button("退出登录") { model.signOutGemini() }
                                    .disabled(model.busy.contains(.gemini))
                            }
                        }
                        Spacer()
                        if let reading {
                            Text(updateAge(since: reading.observed, now: model.now))
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                    HStack(alignment: .top, spacing: 20) {
                        if pool != .codex && !pool.hasExhaustedWeek(reading) {
                            Meter(label: "5 小时剩余", window: reading?.five, windowHours: 5,
                                  observed: reading?.five?.observed ?? reading?.observed, now: model.now)
                        }
                        Meter(label: "本周剩余", window: reading?.week, windowHours: 168,
                              observed: reading?.week?.observed ?? reading?.observed, now: model.now)
                    }
                    if let error = model.errors[pool] {
                        Text("提示 · " + error)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Divider()
            HStack {
                Text("Gemini 自动刷新")
                Spacer()
                Picker("Gemini 自动刷新", selection: $model.geminiRefreshPolicy) {
                    ForEach(GeminiRefreshPolicy.allCases) { policy in
                        Text(policy.label).tag(policy)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }.help("自动避开锁屏与离开电脑时段并附带随机间隔，遇到登录失效立即暂停以降低风控风险。")
            HStack {
                Text("菜单栏字号")
                Picker("菜单栏字号", selection: $model.menuFontSize) {
                    Text("小").tag(MenuFontSize.small)
                    Text("中").tag(MenuFontSize.medium)
                    Text("大").tag(MenuFontSize.large)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Toggle("登录时自动启动", isOn: Binding(
                    get: { model.loginStatus == .enabled },
                    set: { model.setLaunchAtLogin($0) }
                )).toggleStyle(.switch)
            }
            if model.loginStatus == .requiresApproval {
                HStack {
                    Text("自动启动需要在系统设置中允许。")
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                }
            } else if let error = model.loginError {
                Text(error).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text("菜单栏显示")
                ForEach(model.menuPoolOrder.indices, id: \.self) { index in
                    let pool = model.menuPoolOrder[index]
                    Toggle(pool.title, isOn: Binding(
                        get: { model.menuPools.contains(pool) },
                        set: { model.setMenuVisibility($0, for: pool) }
                    )).toggleStyle(.checkbox).fixedSize()
                    if index + 1 < model.menuPoolOrder.count {
                        let hint = "交换 \(pool.title) 和 \(model.menuPoolOrder[index + 1].title) 的位置"
                        Button {
                            model.menuPoolOrder.swapAt(index, index + 1)
                        } label: {
                            Image(systemName: "arrow.left.arrow.right")
                        }
                        .controlSize(.small)
                        .accessibilityLabel(Text(hint))
                        .help(hint)
                    }
                }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
        }.font(.system(size: 13)).controlSize(.regular)
            .padding(16).frame(width: 500).environment(\.locale, Locale(identifier: "zh_CN"))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = Dashboard()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var ticker: Timer?
    private var cliRefresher: Timer?
    private var geminiScheduler: Timer?
    private var wakeWorkItem: DispatchWorkItem?
    private var isScreenLocked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.configureLoginItem()
        model.isUserActiveProvider = { [weak self] in self?.isUserActive() ?? false }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: Panel(model: model))
        model.onChange = { [weak self] in self?.drawTitle() }
        drawTitle()
        model.startInitialRefresh()

        ticker = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.model.now = Date()
            self?.drawTitle()
        }
        // 官方 CLI 服务（Codex / Antigravity）每 5 分钟刷新一次
        cliRefresher = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.model.refreshCLIAuto()
        }
        // 每 30 秒检查 Gemini 是否到达低频随机刷新时间且用户处于活跃状态
        geminiScheduler = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.model.tickGeminiAutoRefresh()
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(willSleep),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(didWake),
                                    name: NSWorkspace.didWakeNotification, object: nil)

        let distributedCenter = DistributedNotificationCenter.default()
        distributedCenter.addObserver(self, selector: #selector(screenLocked),
                                      name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributedCenter.addObserver(self, selector: #selector(screenUnlocked),
                                      name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    private func isUserActive() -> Bool {
        guard !isScreenLocked else { return false }
        let inputEvents: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .flagsChanged]
        let idleSeconds = inputEvents
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? 0
        return idleSeconds < 600
    }

    @objc private func willSleep() {
        wakeWorkItem?.cancel()
        wakeWorkItem = nil
    }

    @objc private func didWake() {
        wakeWorkItem?.cancel()
        // 延迟 5 秒等待系统恢复网络连接后再刷新，避免唤醒瞬间误报错
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.model.refreshCLIAuto()
            self.model.tickGeminiAutoRefresh()
        }
        wakeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    @objc private func screenLocked() {
        isScreenLocked = true
    }

    @objc private func screenUnlocked() {
        isScreenLocked = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.model.tickGeminiAutoRefresh()
        }
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            model.refreshLoginStatus()
            model.now = Date()
            NSApp.activate(ignoringOtherApps: true)
            if let view = popover.contentViewController?.view {
                view.layoutSubtreeIfNeeded()
                popover.contentSize = view.fittingSize
            }
            let anchor = NSRect(x: button.bounds.midX - 0.5, y: button.bounds.minY,
                                width: 1, height: button.bounds.height)
            popover.show(relativeTo: anchor, of: button, preferredEdge: button.isFlipped ? .maxY : .minY)
        }
    }

    private func drawTitle() {
        guard let button = item.button else { return }
        let pools = model.menuPoolOrder.filter(model.menuPools.contains)
        if pools.isEmpty {
            button.image = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: nil)
            button.toolTip = "用量查看"
            button.setAccessibilityLabel("用量查看")
            return
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: CGFloat(model.menuFontSize.rawValue), weight: .medium)
        ]
        var groups: [(logo: NSImage, text: NSString, width: CGFloat)] = []
        var summary = [String]()
        for pool in pools {
            let reading = model.readings[pool]
            let issue = model.errors[pool] != nil
            let (fields, detail) = pool.menuSummary(for: reading, at: model.now)
            let text = (fields.joined(separator: "  ") + (issue ? " !" : "")) as NSString
            groups.append((pool.logo, text, ceil(text.size(withAttributes: attrs).width)))
            summary.append(pool.title + "　" + detail + (issue ? "（刷新失败）" : ""))
        }
        let iconSize: CGFloat = 17, iconGap: CGFloat = 3, groupGap: CGFloat = 12
        let size = NSSize(width: groups.reduce(0) { $0 + iconSize + iconGap + $1.width }
                          + CGFloat(groups.count - 1) * groupGap + 2, height: 22)
        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 1
            for group in groups {
                group.logo.draw(in: NSRect(x: x, y: (size.height - iconSize) / 2, width: iconSize, height: iconSize))
                x += iconSize + iconGap
                let y = floor((size.height - group.text.size(withAttributes: attrs).height) / 2)
                group.text.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
                x += group.width + groupGap
            }
            return true
        }
        image.isTemplate = true
        button.image = image
        let details = summary.joined(separator: "\n")
        button.toolTip = details
        button.setAccessibilityLabel("用量查看，" + details)
    }
}
