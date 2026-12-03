#if canImport(AppKit)
import AppKit
import QuotaTurtlesCore

if CommandLine.arguments.contains("--dump") {
    let args = CommandLine.arguments
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let text = await DebugDump.run(arguments: args)
        FileHandle.standardOutput.write(Data(text.utf8))
        done.signal()
    }
    done.wait()
    exit(0)
}

if CommandLine.arguments.contains("--dump-gemini-ax") {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let summary = GeminiAppReader.inspectLiveSummary()
        FileHandle.standardOutput.write(Data(summary.utf8))
        done.signal()
    }
    done.wait()
    exit(0)
}

if CommandLine.arguments.contains("--self-test") {
    let modelChecks = MainActor.assumeIsolated { AppModelSelfTests.run() }
    final class Box: @unchecked Sendable { var ok = false }
    let box = Box()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        box.ok = await SelfTest.run(additionalChecks: modelChecks)
        done.signal()
    }
    done.wait()
    exit(box.ok ? 0 : 1)
}

MainActor.assumeIsolated {
    let appDelegate = AppDelegate()
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.delegate = appDelegate
    withExtendedLifetime(appDelegate) {
        application.run()
    }
}
#else
import Foundation

FileHandle.standardError.write(Data("QuotaTurtles 是 macOS 菜单栏应用，不能在 Linux 上打开界面。请运行 swift test 验证 QuotaTurtlesCore。\n".utf8))
#endif
