# 用量查看

在 macOS 菜单栏查看 Gemini、Antigravity 的 Gemini 模型池和 Codex。把 **用量查看.app** 拖入 Finder 的「应用程序」文件夹，再从那里双击启动。应用启动后会显示在菜单栏。

## 下载与安装

从 [GitHub Releases](../../releases) 下载 `UsageMenu-v1.2-macOS-universal.dmg`。安装包支持 macOS 13 及以上的 Apple 芯片和 Intel Mac。打开磁盘映像，将「用量查看」拖到「应用程序」。

发布包使用临时签名。macOS 首次打开时可能拦截。如果你确认文件来自此项目的 Release，可按 [Apple 的说明](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac) 在「系统设置 → 隐私与安全性」中选择「仍要打开」。

首次运行会默认开启「登录时自动启动」。点击菜单栏里的用量图标，可在弹窗底部更改这个开关；关闭后，下次登录 Mac 时应用不会自动启动。

菜单栏按 Logo 分组，全部横向显示。Gemini 和 Antigravity 后面依次是 5 小时剩余、5 小时重置倒计时、周剩余。Codex 后面是周剩余和周重置倒计时。菜单栏和弹窗按剩余时长显示倒计时，例如 `1天1时1分`、`1时47分` 或 `47分`。弹窗用「刚刚更新」或「N 分钟前更新」显示距上次成功读取的时间。三个 Logo 取自 CodexBar 0.85.0，已随应用打包。

点击菜单栏可查看各窗口的到期预计剩余。按本周期截至读取时的平均消耗速度外推至重置前，例如半个周期已用 30%，预计到期剩余 40%。缺少重置时间、周期刚开始或读数已过期时显示「—」。弹窗底部的「菜单栏显示」可以单独勾选每个服务。全部取消后，菜单栏仍有一个图标可打开弹窗，弹窗继续显示全部服务。倒计时每 10 秒更新一次，也可手动刷新。

在当前源码版的弹窗底部，点「菜单栏显示」一行中两个服务之间的双向箭头，即可同时调整菜单栏从左到右、用量列表从上到下的顺序。顺序立即生效，重启后也会保留。取消勾选只会在菜单栏隐藏该服务，它在用量列表中仍按所选顺序显示。

Antigravity 周剩余显示为 0% 时，菜单栏按「图标、周重置倒计时、周剩余」排列，弹窗只显示本周额度。刷新读到周剩余达到 1% 后，5 小时额度及其倒计时会自动恢复显示。

| 数据源 | 读取方式 | 自动刷新策略 |
| --- | --- | --- |
| Codex | 调用已登录的官方 Codex 客户端，通过 `app-server` 的 `account/rateLimits/read` 读取当前账户限额。 | 每 5 分钟刷新（仅在菜单栏展示时）。 |
| Antigravity | 调用已登录的官方 `agy -p /usage --output-format json`，读取 Gemini 模型池的 5 小时和每周窗口。 | 每 5 分钟刷新（仅在菜单栏展示时）。 |
| Gemini | 使用本应用独立 WebKit 会话加载官方 `https://gemini.google.com/usage` 页面，仅以只读方式读取渲染后的页面文案，不调用私有 GraphQL 接口。 | 默认每 15 分钟附带 ±20% 随机抖动刷新（弹窗可切换 15 分 / 30 分 / 仅手动），仅在未锁屏且 10 分钟内有操作时触发；选「仅手动」时启动也不自动请求。未登录、认证失效或遇 401/403 时立即熔断暂停；遇 HTTP 429 临时限流保留旧读数与登录态并进入长冷却退避，普通网络超时执行指数退避。 |

客户端未返回的数字或日期显示为「—」。刷新失败时菜单栏以「!」标识，弹窗会显示原因。临时网络错误保留上次有效读数，窗口已到重置时间后会隐藏旧百分比。

## 连接与退出 Gemini

1. 在菜单栏弹窗的 Gemini 一栏点击「登录 Gemini」，在 Google 官方页面完成登录（无需常驻开启 Chrome 或官方 Gemini 客户端）。
2. 进入 Gemini 用量页后点「完成并刷新」，应用会优先直接读取当前已打开的页面，之后按低频随机策略在后台复用会话自动更新。
3. 如需切换账号或彻底移除本地会话，点击 Gemini 一栏的「退出登录」即可清除本应用独立容器中的 Google 登录数据。

## 从源码构建与测试

在安装了 Xcode Command Line Tools 的 Mac 上运行 `./build.sh`，会生成适用于当前处理器的本地签名应用。运行 `./build.sh --universal` 可生成同时支持 Apple 芯片和 Intel 的版本。

运行单元测试：

```bash
xcrun swiftc -swift-version 5 Sources/Quota.swift Sources/CLI.swift Sources/GeminiParser.swift Tests/QuotaChecks.swift -o /tmp/quota_checks && /tmp/quota_checks && rm -f /tmp/quota_checks
```

## 许可证

源码采用 [MIT 许可证](LICENSE)，版权所有 © 2026 梅凯。来自 CodexBar 的服务图标随附 [第三方版权与许可声明](Resources/Logos/LICENSE-CodexBar.txt)，各品牌标识归其权利人所有。

## 支持项目

如果「用量查看」对你有帮助，欢迎自愿赞助，支持后续维护。点击图片可查看原图。

| 微信支付 | 支付宝 |
| :---: | :---: |
| <a href="docs/support/wechat-pay.jpg"><img src="docs/support/wechat-pay.jpg" alt="微信支付赞助二维码" width="300"></a> | <a href="docs/support/alipay.jpg"><img src="docs/support/alipay.jpg" alt="支付宝赞助二维码" width="300"></a> |
