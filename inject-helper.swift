import CoreGraphics
import Carbon.HIToolbox
import AppKit
import Foundation

let triggerFile = "/tmp/voiceinput_inject.txt"

if CommandLine.arguments.count > 1 && CommandLine.arguments[1] == "--daemon" {
    if !FileManager.default.fileExists(atPath: triggerFile) {
        FileManager.default.createFile(atPath: triggerFile, contents: nil)
    }
    
    print("inject-helper daemon running (polling), watching \(triggerFile)")
    
    while true {
        if let text = try? String(contentsOfFile: triggerFile, encoding: .utf8),
           !text.isEmpty {
            try? "".write(toFile: triggerFile, atomically: false, encoding: .utf8)
            injectNow(text)
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
} else {
    guard CommandLine.arguments.count > 1 else { exit(1) }
    injectNow(CommandLine.arguments[1])
}

func activateTargetTab() -> String? {
    let override = (try? String(contentsOfFile: "/tmp/voiceinput_target_override.txt", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let tty = (try? String(contentsOfFile: "/tmp/voiceinput_target_tty.txt", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !override.isEmpty || tty.hasPrefix("/dev/tty") else {
        injectionLog("Refusing injection: no captured Terminal TTY")
        return nil
    }
    return activateByOverride(override.isEmpty ? "tty:" + tty : override)
}

func activateByOverride(_ target: String) -> String? {
    let script = """
    on run argv
        set target to item 1 of argv
        tell application "Terminal"
            set windowIDs to id of every window
            set tabCount to 0
            repeat with wid in windowIDs
                if contents of wid is not missing value then
                    set w to window id (contents of wid)
                    repeat with t in tabs of w
                        set tabCount to tabCount + 1
                        set candidateTTY to tty of t
                        set matchesTarget to false
                        if target starts with "tty:" then
                            set matchesTarget to candidateTTY is text 5 thru -1 of target
                        else if target starts with "tab:" then
                            set matchesTarget to (tabCount as text) is text 5 thru -1 of target
                        else if target starts with "name:" then
                            set matchesTarget to name of w contains text 6 thru -1 of target
                        end if
                        if matchesTarget and candidateTTY is not missing value then
                            set selected tab of w to t
                            set miniaturized of w to false
                            set frontmost of w to true
                            activate
                            return candidateTTY
                        end if
                    end repeat
                end if
            end repeat
        end tell
        error "Target Terminal tab not found" number 1001
    end run
    """
    guard let tty = runTerminalScript(script, arguments: [target]) else { return nil }
    for _ in 0..<20 {
        if terminalHasFocus(tty) {
            injectionLog("Activated target \(target), verified TTY \(tty)")
            return tty
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    injectionLog("Refusing injection: target \(target) did not gain keyboard focus")
    return nil
}

func injectionLog(_ message: String) {
    let url = URL(fileURLWithPath: "/tmp/voiceinput_inject.log")
    let data = Data("\(Date()): \(message)\n".utf8)
    if let file = try? FileHandle(forWritingTo: url) {
        file.seekToEndOfFile()
        file.write(data)
        file.closeFile()
    } else {
        try? data.write(to: url)
    }
}

func runTerminalScript(_ script: String, arguments: [String] = []) -> String? {
    let process = Process()
    let output = Pipe()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", script] + arguments
    process.standardOutput = output
    process.standardError = errors
    do {
        try process.run()
    } catch {
        injectionLog("Cannot start osascript: \(error)")
        return nil
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        injectionLog("Terminal activation/query failed: \(error)")
        return nil
    }
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

func terminalHasFocus(_ tty: String) -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication,
          app.bundleIdentifier == "com.apple.Terminal",
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
          let window = windows.first(where: { item in
                        (item[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier &&
                        (item[kCGWindowLayer as String] as? Int) == 0
                    }),
          let windowID = window[kCGWindowNumber as String] as? Int else { return false }
    // Terminal's scripting order can differ from the onscreen window order across Spaces.
    let actualTTY = runTerminalScript("tell application \"Terminal\" to return tty of selected tab of window id \(windowID)")
    return actualTTY == tty
}

func injectNow(_ text: String) {
    let targetPidStr = (try? String(contentsOfFile: "/tmp/voiceinput_target_app.txt", encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let genericApp = !targetPidStr.isEmpty && targetPidStr != "0"
    let targetTTY: String?
    let targetPID: Int32?
    if genericApp {
        guard let pid = Int32(targetPidStr), let app = NSRunningApplication(processIdentifier: pid),
              app.activate() else {
            injectionLog("Refusing injection: captured app \(targetPidStr) unavailable")
            return
        }
        targetPID = pid
        targetTTY = nil
        Thread.sleep(forTimeInterval: 0.3)
    } else {
        guard let tty = activateTargetTab() else { return }
        targetTTY = tty
        targetPID = nil
    }
    func targetHasFocus() -> Bool {
        if let tty = targetTTY { return terminalHasFocus(tty) }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
    }
    guard targetHasFocus() else {
        injectionLog("Refusing paste: captured target is not focused")
        return
    }

    let pasteboard = NSPasteboard.general
    let old = pasteboard.string(forType: .string)
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    defer {
        Thread.sleep(forTimeInterval: 0.2)
        pasteboard.clearContents()
        if let old = old { pasteboard.setString(old, forType: .string) }
    }
    let source = CGEventSource(stateID: .hidSystemState)
    let vDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
    let vUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
    vDown?.flags = .maskCommand
    vUp?.flags = .maskCommand
    vDown?.post(tap: .cghidEventTap)
    vUp?.post(tap: .cghidEventTap)

    if !genericApp {
        Thread.sleep(forTimeInterval: 0.3)
        guard targetHasFocus() else {
            injectionLog("Refusing Enter: focus changed after paste")
            return
        }
        let enterDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true)
        let enterUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
        enterDown?.post(tap: .cghidEventTap)
        enterUp?.post(tap: .cghidEventTap)
    }
    injectionLog("Injected into \(targetTTY ?? "app:" + targetPidStr)")
}
