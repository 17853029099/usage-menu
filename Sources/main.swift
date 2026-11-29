import AppKit
import Darwin

// 忽略 SIGPIPE，避免子进程异常退出时写入标准输入管道导致应用闪退。
signal(SIGPIPE, SIG_IGN)

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
