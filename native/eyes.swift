// eyes: the whole screen for Claude Code. It sees the screen (ScreenCaptureKit),
// reads it (Vision text recognition) and drives the real mouse and keyboard
// (CGEvent) at a human pace. scripts/eyes builds it on first use:
//   swiftc -O -swift-version 5 eyes.swift -o eyes-helper
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

setvbuf(stdout, nil, _IOLBF, 0)

let env = ProcessInfo.processInfo.environment
let dir = env["EYES_DIR"] ?? NSHomeDirectory() + "/.cache/eyes"
let selfApp = env["EYES_SELF_APP"] ?? ""
let fm = FileManager.default

// MARK: - Files

func now() -> Double { Date().timeIntervalSince1970 }

func die(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func file(_ name: String) -> String { dir + "/" + name }

func save(_ name: String, _ data: Data) {
    let tmp = file(name + ".tmp")
    fm.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600])
    _ = rename(tmp, file(name))
}

func encode(_ value: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: value)) ?? Data("null".utf8)
}

func load(_ name: String) -> Any? {
    guard let data = fm.contents(atPath: file(name)) else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

func modified(_ name: String) -> Double {
    let attrs = try? fm.attributesOfItem(atPath: file(name))
    return (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
}

func touch(_ name: String) {
    if !fm.fileExists(atPath: file(name)) { save(name, Data()) }
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: file(name))
}

func orNull(_ value: String?) -> Any {
    if let value { return value }
    return NSNull()
}

// MARK: - Windows

struct Win {
    let app: String
    let pid: Int
    let title: String
    let rect: CGRect
    var id: Int = 0  // the CGWindowID, which events posted to the app name as their target
    var json: [String: Any] {
        ["app": app, "title": title, "x": Int(rect.minX), "y": Int(rect.minY), "w": Int(rect.width), "h": Int(rect.height)]
    }
}

let ignoredOwners: Set<String> = ["Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center", "WindowManager", "Spotlight"]

/// On-screen app windows, front to back.
func windows() -> [Win] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { w in
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let owner = w[kCGWindowOwnerName as String] as? String, !ignoredOwners.contains(owner),
              let bounds = w[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 60, rect.height > 60,
              ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.05 else { return nil }
        return Win(app: owner, pid: w[kCGWindowOwnerPID as String] as? Int ?? 0, title: w[kCGWindowName as String] as? String ?? "", rect: rect,
                   id: w[kCGWindowNumber as String] as? Int ?? 0)
    }
}

/// The window the person works in: the topmost one that is not the terminal Claude runs in.
func workWindow(_ wins: [Win]) -> Win? { wins.first { $0.app != selfApp } ?? wins.first }

func windowAt(_ point: CGPoint, _ wins: [Win]) -> Win? { wins.first { $0.rect.contains(point) } }

/// Whether a click at p reaches the windows: the main screen minus the menu bar and the Dock (top-left points).
/// The Dock's own window spans the whole screen, so its bar can't be told apart by window bounds.
func clickable(_ p: CGPoint) -> Bool {
    guard let screen = NSScreen.screens.first else { return true }
    let v = screen.visibleFrame
    return CGRect(x: v.minX, y: screen.frame.height - v.maxY, width: v.width, height: v.height).contains(p)
}

// MARK: - Who may be driven

// Password managers are never captured or driven. The person adds read-only apps
// in ~/.config/eyes/config.json: {"readOnlyApps": ["Google Chrome"]}.
let privateApps: Set<String> = ["1Password", "1Password 7", "Bitwarden", "Keychain Access", "Passwords", "LastPass", "Dashlane", "KeePassXC", "Enpass", "Proton Pass"]
// Terminals and editors take pointer moves, clicks and scrolling, never typing: keys there run commands.
let pointerOnlyApps: Set<String> = ["Terminal", "iTerm2", "Hyper", "Ghostty", "Warp", "WezTerm", "Alacritty", "kitty", "Code", "Visual Studio Code", "Cursor", "Windsurf", "Xcode", "Zed", "IntelliJ IDEA", "WebStorm", "PyCharm", "Android Studio", "Claude"]

func readOnlyApps() -> Set<String> {
    let path = NSHomeDirectory() + "/.config/eyes/config.json"
    guard let data = fm.contents(atPath: path),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = object["readOnlyApps"] as? [String] else { return privateApps }
    return privateApps.union(list)
}

enum Reach { case pointer, keys }

func allow(_ reach: Reach, at point: CGPoint?, _ what: String) {
    if fm.fileExists(atPath: file("control-off")) { die("eyes: \(what) refused: control is off (`eyes control on` turns it back on)", 4) }
    if !AXIsProcessTrusted() {
        die("eyes: \(what) needs Accessibility for your terminal app: System Settings > Privacy & Security > Accessibility", 5)
    }
    let wins = windows()
    let front = wins.first?.app ?? ""
    let target = point.flatMap { windowAt($0, wins)?.app } ?? keyApp ?? front
    // In ghost mode events go only to the target app, so what is in front doesn't matter.
    let apps = ghostMode() ? Set([target]) : Set([front, target])
    let readOnly = readOnlyApps()
    for app in apps where readOnly.contains(app) {
        die("eyes: \(what) refused: \(app) is read-only for eyes", 4)
    }
    if reach == .keys {
        for app in apps where pointerOnlyApps.contains(app) {
            die("eyes: \(what) refused: \(app) takes pointer moves, clicks and scrolling only; no typing, keys, right-clicks or drags", 4)
        }
    }
}

func logAction(_ name: String, _ detail: String) {
    let line = String(decoding: encode(["ts": now(), "a": name, "d": detail, "app": windows().first?.app ?? ""]), as: UTF8.self) + "\n"
    let path = file("actions.jsonl")
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        fm.createFile(atPath: path, contents: Data(line.utf8), attributes: [.posixPermissions: 0o600])
    }
    if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 64_000,
       let text = try? String(contentsOfFile: path, encoding: .utf8) {
        save("actions.jsonl", Data((text.split(separator: "\n").suffix(60).joined(separator: "\n") + "\n").utf8))
    }
}

func recentActions(_ count: Int) -> [[String: Any]] {
    guard let text = try? String(contentsOfFile: file("actions.jsonl"), encoding: .utf8) else { return [] }
    return text.split(separator: "\n").suffix(count).compactMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
}

// MARK: - Mouse and keyboard

let source = CGEventSource(stateID: .hidSystemState)

struct Takeover: Error {}

func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

func clamp(_ p: CGPoint) -> CGPoint {
    let b = CGDisplayBounds(CGMainDisplayID())
    return CGPoint(x: min(max(p.x, b.minX), b.maxX - 1), y: min(max(p.y, b.minY), b.maxY - 1))
}

func postMouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
    guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: clicks)
    event.post(tap: .cghidEventTap)
}

/// Moves the pointer along a gentle curve, easing in and out, as a hand does.
/// Throws Takeover when the person moves the mouse meanwhile.
func glide(to rawTarget: CGPoint, ms: Int = 0, dragging: CGMouseButton? = nil) throws {
    let target = clamp(rawTarget)
    let start = pointer()
    let dx = target.x - start.x, dy = target.y - start.y
    let distance = (dx * dx + dy * dy).squareRoot()
    if distance < 1 { return }
    let duration = ms > 0 ? Double(ms) : handTime(distance)
    let steps = max(10, Int(duration / 8))
    let nx = -dy / distance, ny = dx / distance
    let bend = CGFloat.random(in: -0.10...0.10) * distance
    let c1 = CGPoint(x: start.x + dx * 0.3 + nx * bend, y: start.y + dy * 0.3 + ny * bend)
    let c2 = CGPoint(x: start.x + dx * 0.75 + nx * bend * 0.5, y: start.y + dy * 0.75 + ny * bend * 0.5)
    let tolerance = max(40, 4 * distance / CGFloat(steps))
    let type: CGEventType = dragging == nil ? .mouseMoved : (dragging == .right ? .rightMouseDragged : .leftMouseDragged)
    var last = start
    for i in 1...steps {
        let u = Double(i) / Double(steps)
        let t = CGFloat(u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2)
        let m = 1 - t
        let p = CGPoint(
            x: m * m * m * start.x + 3 * m * m * t * c1.x + 3 * m * t * t * c2.x + t * t * t * target.x,
            y: m * m * m * start.y + 3 * m * m * t * c1.y + 3 * m * t * t * c2.y + t * t * t * target.y)
        let at = pointer()
        if hypot(at.x - last.x, at.y - last.y) > tolerance { throw Takeover() }
        postMouse(type, p, dragging ?? .left)
        last = p
        usleep(useconds_t(duration * 1000 / Double(steps)))
    }
    postMouse(type, target, dragging ?? .left)
}

/// A person's short pause: aiming before a click, a breath between two flicks.
func pause(_ range: ClosedRange<Int>) { usleep(useconds_t(Int.random(in: range))) }

/// How long a hand takes to cover a distance (Fitts's law, a ~20-point target): quick on short hops,
/// never a slow crawl. 3 points take ~130 ms, 300 points ~350 ms, a whole screen ~520 ms.
func handTime(_ distance: CGFloat) -> Double {
    let base = 110 + 60 * log2(1 + Double(distance) / 20)
    return min(560, max(120, base * Double.random(in: 0.9...1.1)))
}

// MARK: - The AI's own cursor (ghost mode)

// In ghost mode, eyes never touches the person's pointer. It has its own cursor, drawn by the watcher
// from ghost.json, and its clicks, keys and wheel events are posted to the target app's process, so the
// person keeps the real pointer and keyboard. `eyes mode real` goes back to driving the real pointer.
func ghostMode() -> Bool { !fm.fileExists(atPath: file("mode-real")) }

let ghostSource = CGEventSource(stateID: .privateState)  // its own key and button state, apart from the person's

func ghostSpot() -> CGPoint {
    guard let o = load("ghost.json") as? [String: Any], let x = o["x"] as? Double, let y = o["y"] as? Double else {
        let b = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: b.midX, y: b.midY)
    }
    return CGPoint(x: x, y: y)
}

func setGhost(_ p: CGPoint, pressed: Bool = false) {
    save("ghost.json", encode(["x": Double(p.x), "y": Double(p.y), "ts": now(), "down": pressed]))
}

/// Moves the AI cursor along the same eased, slightly curved path a hand takes, writing each step for the watcher.
func ghostGlide(to rawTarget: CGPoint) {
    let target = clamp(rawTarget)
    let start = ghostSpot()
    let dx = target.x - start.x, dy = target.y - start.y
    let distance = (dx * dx + dy * dy).squareRoot()
    if distance < 1 { setGhost(target); return }
    let duration = handTime(distance)
    let steps = max(8, Int(duration / 16))
    let nx = -dy / distance, ny = dx / distance
    let bend = CGFloat.random(in: -0.08...0.08) * distance
    let c1 = CGPoint(x: start.x + dx * 0.3 + nx * bend, y: start.y + dy * 0.3 + ny * bend)
    let c2 = CGPoint(x: start.x + dx * 0.75 + nx * bend * 0.5, y: start.y + dy * 0.75 + ny * bend * 0.5)
    for i in 1...steps {
        let u = Double(i) / Double(steps)
        let t = CGFloat(u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2)
        let m = 1 - t
        setGhost(CGPoint(
            x: m * m * m * start.x + 3 * m * m * t * c1.x + 3 * m * t * t * c2.x + t * t * t * target.x,
            y: m * m * m * start.y + 3 * m * m * t * c1.y + 3 * m * t * t * c2.y + t * t * t * target.y))
        usleep(useconds_t(duration * 1000 / Double(steps)))
    }
    setGhost(target)
}

/// A mouse event delivered straight to the app that owns the window at p: the real pointer stays put.
func ghostMouse(_ type: CGEventType, _ p: CGPoint, _ win: Win, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
    guard let event = CGEvent(mouseEventSource: ghostSource, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    event.setIntegerValueField(.mouseEventClickState, value: clicks)
    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(win.id))
    event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(win.id))
    event.postToPid(pid_t(win.pid))
}

/// Set by --soft: click by posting to the app's process only (no real click; some pages won't count it).
var softClicks = false

/// The app in front now. NSWorkspace hears that it changed only while the run loop runs, which a command never does,
/// so a wait that only slept kept reading the app from before: the browser came forward, and eyes, still seeing the
/// terminal, gave up on it. The loop gets a moment before every read.
func frontApp() -> NSRunningApplication? {
    CFRunLoopRunInMode(.defaultMode, 0, false)
    return NSWorkspace.shared.frontmostApplication
}

/// A real click for the AI cursor: the pointer hops to the spot, clicks with hardware events (so browsers count
/// it as a person's gesture: file pickers, menus, anything), and hops straight back to where the person left it,
/// in about 30 ms. The app that was in front gets the front back.
func realClick(at p: CGPoint, button: CGMouseButton, count: Int) {
    let home = pointer()
    let previous = frontApp()
    let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
    source?.localEventsSuppressionInterval = 0
    // An app in the background spends the first click on coming forward, so it comes forward first.
    if let owner = windowAt(p, windows()), owner.pid != Int(frontApp()?.processIdentifier ?? 0),
       let app = NSRunningApplication(processIdentifier: pid_t(owner.pid)) {
      app.activate()
      for _ in 0..<25 where frontApp()?.processIdentifier != pid_t(owner.pid) { usleep(10_000) }
      usleep(40_000)
    }
    CGWarpMouseCursorPosition(p)
    for n in 1...count {
        postMouse(down, p, button, clicks: Int64(n))
        usleep(UInt32.random(in: 12_000...22_000))
        postMouse(up, p, button, clicks: Int64(n))
        if n < count { usleep(UInt32.random(in: 60_000...90_000)) }
    }
    usleep(8_000)
    CGWarpMouseCursorPosition(home)
    // A real click brings its app forward, which happens a moment later; once it has, the person's app comes back
    // (unless the click was in it), so their typing never lands in the clicked app.
    guard let previous, windowAt(p, windows())?.pid != Int(previous.processIdentifier) else { return }
    for _ in 0..<40 where frontApp()?.processIdentifier == previous.processIdentifier { usleep(10_000) }
    for _ in 0..<3 {
        previous.activate()
        usleep(60_000)
        if frontApp()?.processIdentifier == previous.processIdentifier { break }
    }
}

func ghostClick(at p: CGPoint, button: CGMouseButton, count: Int) throws {
    guard let win = windowAt(p, windows()) else {
        throw NSError(domain: "eyes", code: 6, userInfo: [NSLocalizedDescriptionKey: "no window at \(Int(p.x)),\(Int(p.y))"])
    }
    ghostGlide(to: p)
    pause(60_000...120_000)
    setGhost(p, pressed: true)
    defer { setGhost(p) }
    if !softClicks { realClick(at: p, button: button, count: count); return }
    let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
    for n in 1...count {
        ghostMouse(down, p, win, button, clicks: Int64(n))
        pause(50_000...90_000)
        ghostMouse(up, p, win, button, clicks: Int64(n))
        if n < count { pause(80_000...130_000) }
    }
}

func ghostKey(_ code: CGKeyCode, flags: CGEventFlags, to pid: Int) {
    for isDown in [true, false] {
        guard let event = CGEvent(keyboardEventSource: ghostSource, virtualKey: code, keyDown: isDown) else { continue }
        event.flags = flags
        event.postToPid(pid_t(pid))
        if isDown { pause(40_000...80_000) }
    }
}

func ghostScroll(dy: Int, dx: Int, at p: CGPoint) {
    guard let win = windowAt(p, windows()) else { return }
    ghostGlide(to: p)
    var leftY = dy, leftX = dx
    while leftY != 0 || leftX != 0 {
        let partY = leftY.signum() * min(abs(leftY), 500), partX = leftX.signum() * min(abs(leftX), 500)
        let steps = 24
        var sentY = 0, sentX = 0
        for i in 1...steps {
            let eased = 1 - pow(1 - Double(i) / Double(steps), 3)
            let wantY = Int((Double(partY) * eased).rounded()), wantX = Int((Double(partX) * eased).rounded())
            if let event = CGEvent(scrollWheelEvent2Source: ghostSource, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(-(wantY - sentY)), wheel2: Int32(-(wantX - sentX)), wheel3: 0) {
                event.location = p
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(win.id))
                event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(win.id))
                event.postToPid(pid_t(win.pid))
            }
            sentY = wantY
            sentX = wantX
            usleep(16_000)
        }
        leftY -= partY
        leftX -= partX
        if leftY != 0 || leftX != 0 { pause(150_000...300_000) }
    }
}

/// A freshly launched app ignores synthetic clicks until it has had keyboard input (seen on macOS 27 with TextEdit),
/// so clicks and drags start with a modifier event that presses nothing: no key, no modifier, nothing to act on.
func wake() {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true) else { return }
    event.type = .flagsChanged
    event.flags = []
    event.post(tap: .cghidEventTap)
}

func click(at p: CGPoint?, button: CGMouseButton, count: Int) throws {
    wake()
    if let p { try glide(to: p) }
    pause(80_000...180_000)
    let at = pointer()
    let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
    for n in 1...count {
        postMouse(down, at, button, clicks: Int64(n))
        pause(60_000...120_000)
        postMouse(up, at, button, clicks: Int64(n))
        if n < count { pause(90_000...150_000) }
    }
}

func drag(from a: CGPoint, to b: CGPoint) throws {
    wake()
    try glide(to: a)
    pause(80_000...180_000)
    postMouse(.leftMouseDown, a)
    defer { postMouse(.leftMouseUp, pointer()) }
    pause(150_000...250_000)
    try glide(to: b, dragging: .left)
    pause(100_000...180_000)
}

/// Scrolls with real wheel events (pixels) so it scrolls whatever is under the pointer:
/// a page, a pane, a list. A long scroll is several flicks of up to 500 points with a
/// breath between them, as a hand on a trackpad does. dy > 0 scrolls down.
func scroll(dy: Int, dx: Int, ms: Int) throws {
    var leftY = dy, leftX = dx
    var isFirst = true
    while leftY != 0 || leftX != 0 {
        if !isFirst { pause(200_000...450_000) }
        isFirst = false
        let partY = leftY.signum() * min(abs(leftY), 500)
        let partX = leftX.signum() * min(abs(leftX), 500)
        try flick(dy: partY, dx: partX, ms: ms > 0 ? ms : Int.random(in: 350...650))
        leftY -= partY
        leftX -= partX
    }
}

/// One flick: wheel events easing out over `ms`.
func flick(dy: Int, dx: Int, ms: Int) throws {
    let duration = ms
    let steps = max(8, duration / 14)
    var sentY = 0, sentX = 0
    let anchor = pointer()
    for i in 1...steps {
        let u = Double(i) / Double(steps)
        let eased = 1 - pow(1 - u, 3)
        let wantY = Int((Double(dy) * eased).rounded()), wantX = Int((Double(dx) * eased).rounded())
        let stepY = wantY - sentY, stepX = wantX - sentX
        sentY = wantY
        sentX = wantX
        let at = pointer()
        if hypot(at.x - anchor.x, at.y - anchor.y) > 30 { throw Takeover() }
        if stepY != 0 || stepX != 0,
           let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-stepY), wheel2: Int32(-stepX), wheel3: 0) {
            event.post(tap: .cghidEventTap)
        }
        usleep(useconds_t(duration * 1000 / steps))
    }
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
    "delete": 51, "backspace": 51, "escape": 53, "esc": 53, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96,
    "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111, "home": 115, "pageup": 116,
    "forwarddelete": 117, "end": 119, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
]

func key(_ combo: String) {
    var flags: CGEventFlags = []
    var code: CGKeyCode?
    for part in combo.lowercased().split(separator: "+").map(String.init) {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "alt", "opt", "option": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: code = keyCodes[part]
        }
    }
    guard let code else { die("eyes: unknown key in \(combo)", 2) }
    pause(50_000...120_000)
    if let keyPid { ghostKey(code, flags: flags, to: keyPid); return }
    for isDown in [true, false] {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown) else { continue }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        if isDown { pause(60_000...110_000) }
    }
}

/// In ghost mode, keys and typing go to this app's process instead of whatever is in front.
var keyPid: Int?
var keyApp: String?

let typingWordsPerMinute = 40.0
let typingMsPerCharacter = 60_000 / (typingWordsPerMinute * 5)  // a word is five characters: 300 ms

/// Types at about 40 words a minute, unevenly as a person does, with the longer
/// pauses people make after words and sentences.
func typeText(_ text: String) {
    for ch in text {
        if ch == "\n" { key("return"); continue }
        let units = Array(String(ch).utf16)
        let hold = Int.random(in: 30_000...70_000)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: keyPid == nil ? source : ghostSource, virtualKey: 0, keyDown: isDown) else { continue }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            if let keyPid { event.postToPid(pid_t(keyPid)) } else { event.post(tap: .cghidEventTap) }
            if isDown { usleep(useconds_t(hold)) }
        }
        let gap = (typingMsPerCharacter * 1000 - Double(hold)) * Double.random(in: 0.6...1.4)
        usleep(useconds_t(max(0, gap)))
        if ".!?,;:".contains(ch) { pause(150_000...350_000) }
        else if ch == " ", Int.random(in: 0..<6) == 0 { pause(120_000...300_000) }
    }
}

// MARK: - Seeing

final class Screen {
    var filter: SCContentFilter?
    var size = CGSize.zero
    var scale: CGFloat = 2
    var loadedAt = 0.0

    func shot() async throws -> CGImage {
        if filter == nil || now() - loadedAt > 20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let main = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
                throw NSError(domain: "eyes", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display to capture"])
            }
            let mine = content.applications.filter { $0.processID == getpid() }  // the AI cursor stays out of the picture
            filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            size = CGSize(width: display.width, height: display.height)
            if let mode = CGDisplayCopyDisplayMode(display.displayID), display.width > 0 {
                scale = CGFloat(mode.pixelWidth) / CGFloat(display.width)
            }
            loadedAt = now()
        }
        let config = SCStreamConfiguration()
        config.width = Int(size.width * scale)
        config.height = Int(size.height * scale)
        config.showsCursor = true
        guard let filter else { throw NSError(domain: "eyes", code: 2) }
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

let screen = Screen()

func pixels(_ image: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: w * h * 4)
    buffer.withUnsafeMutableBytes { raw in
        guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return buffer
}

/// A 240-pixel-wide RGB thumbnail for the panel, and its grey copy to spot changes.
func thumbnail(_ image: CGImage) -> (Data, [UInt8]) {
    let w = 240
    let h = max(1, Int((Double(w) * Double(image.height) / Double(image.width)).rounded()))
    let px = pixels(image, w, h)
    var rgb = [UInt8]()
    var grey = [UInt8]()
    rgb.reserveCapacity(w * h * 3)
    grey.reserveCapacity(w * h)
    var i = 0
    while i < px.count {
        rgb.append(px[i]); rgb.append(px[i + 1]); rgb.append(px[i + 2])
        grey.append(UInt8((Int(px[i]) * 3 + Int(px[i + 1]) * 6 + Int(px[i + 2])) / 10))
        i += 4
    }
    return (encode(["w": w, "h": h, "rgb": Data(rgb).base64EncodedString()]), grey)
}

/// A picture with a coordinate grid in screen points, so what's seen in it can be clicked exactly: a faint line every
/// `step` points, labelled with its x or y. `origin` is the screen point at the image's top-left, `scale` image
/// pixels per point.
func gridded(_ image: CGImage, origin: CGPoint, scale: CGFloat, step: CGFloat) -> CGImage {
    let w = image.width, h = image.height
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ns
    let line = NSColor(calibratedRed: 1, green: 0.25, blue: 0.1, alpha: 0.45)
    let font = NSFont.monospacedSystemFont(ofSize: 10 * scale, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white,
                                                .backgroundColor: NSColor(calibratedRed: 1, green: 0.25, blue: 0.1, alpha: 0.85)]
    var x = (origin.x / step).rounded(.up) * step
    while (x - origin.x) * scale < CGFloat(w) {
        let px = (x - origin.x) * scale
        line.setStroke()
        let path = NSBezierPath(); path.move(to: CGPoint(x: px, y: 0)); path.line(to: CGPoint(x: px, y: CGFloat(h))); path.lineWidth = max(1, scale * 0.6); path.stroke()
        NSAttributedString(string: " \(Int(x)) ", attributes: attrs).draw(at: CGPoint(x: px + 2, y: CGFloat(h) - 14 * scale))
        x += step
    }
    var y = (origin.y / step).rounded(.up) * step
    while (y - origin.y) * scale < CGFloat(h) {
        let py = CGFloat(h) - (y - origin.y) * scale
        line.setStroke()
        let path = NSBezierPath(); path.move(to: CGPoint(x: 0, y: py)); path.line(to: CGPoint(x: CGFloat(w), y: py)); path.lineWidth = max(1, scale * 0.6); path.stroke()
        NSAttributedString(string: " \(Int(y)) ", attributes: attrs).draw(at: CGPoint(x: 2, y: py + 2))
        y += step
    }
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage() ?? image
}

func saveJPEG(_ image: CGImage, _ name: String, width: Int) {
    var out = image
    if image.width > width {
        let h = Int(Double(width) * Double(image.height) / Double(image.width))
        if let context = CGContext(data: nil, width: width, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: h))
            if let scaled = context.makeImage() { out = scaled }
        }
    }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, out, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
    if CGImageDestinationFinalize(destination) { save(name, data as Data) }
}

// MARK: - Reading

struct Line {
    let t: String
    let x: Int
    let y: Int
    let w: Int
    let h: Int
    var json: [String: Any] { ["t": t, "x": x, "y": y, "w": w, "h": h] }
    var center: CGPoint { CGPoint(x: x + w / 2, y: y + h / 2) }
}

extension Line {
    init?(json: [String: Any]) {
        guard let t = json["t"] as? String, let x = json["x"] as? Int, let y = json["y"] as? Int,
              let w = json["w"] as? Int, let h = json["h"] as? Int else { return nil }
        self.init(t: t, x: x, y: y, w: w, h: h)
    }
}

/// Text on screen with its place in screen points, top to bottom.
func recognize(_ image: CGImage, accurate: Bool) -> [Line] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = accurate ? .accurate : .fast
    request.usesLanguageCorrection = accurate
    request.recognitionLanguages = ["en-US"]
    request.minimumTextHeight = 0.006  // small print in dense pages still counts
    try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    let points = CGDisplayBounds(CGMainDisplayID()).size
    let lines: [Line] = (request.results ?? []).compactMap { observation in
        guard let best = observation.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
        let box = observation.boundingBox
        return Line(t: best.string, x: Int(box.minX * points.width), y: Int((1 - box.maxY) * points.height),
                    w: Int(box.width * points.width), h: Int(box.height * points.height))
    }
    return lines.sorted { abs($0.y - $1.y) > 5 ? $0.y < $1.y : $0.x < $1.x }
}

func savedLines() -> [Line] {
    guard let object = load("ocr.json") as? [String: Any], let raw = object["lines"] as? [[String: Any]] else { return [] }
    return raw.compactMap(Line.init(json:))
}

/// Lines a window shows on top: hidden ones and the terminal's own text left out.
func linesOf(_ target: Win?, _ lines: [Line], _ wins: [Win]) -> [Line] {
    lines.filter { line in
        guard let top = windowAt(line.center, wins) else { return target == nil }
        if let target { return top.app == target.app && top.title == target.title }
        return top.app != selfApp
    }
}

/// What a window shows, in exact words where the app gives them: every text run, button, link, tab and
/// field (with its value) from Accessibility, plus only the pixel-read lines that fall outside all of those
/// (text in images, canvases, apps that expose nothing). An app that exposes too little keeps the OCR alone.
/// Whether an element sits inside a given container in the app's tree (a dialog, say), not merely under it on screen.
func descends(_ node: AXUIElement, from container: AXUIElement) -> Bool {
    var current: AXUIElement? = node
    for _ in 0..<40 {
        guard let c = current else { return false }
        if CFEqual(c, container) { return true }
        current = axElement(c, kAXParentAttribute)
    }
    return false
}

/// Puts each element where it is really drawn. Accessibility's positions can be off (Firefox reports a dialog's
/// controls lower than they appear over a scrolled page), so an element whose words are drawn on screen takes the
/// position of those drawn words: the pixels are the truth. One matching drawn line within 160 points is required;
/// fields, boxes and icons (no words of their own drawn) keep Accessibility's position.
func placed(_ els: [Element], _ ocr: [Line]) -> [Element] {
    func key(_ s: String) -> String { s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
    let snappable: Set<String> = ["AXStaticText", "AXHeading", "AXButton", "AXLink", "AXTab", "AXMenuItem", "AXMenuButton", "AXPopUpButton"]
    return els.map { e in
        let words = key(e.text)
        guard snappable.contains(e.role), words.count >= 2 else { return e }
        let near = ocr.filter { key($0.t) == words && hypot(CGFloat($0.center.x) - e.frame.midX, CGFloat($0.center.y) - e.frame.midY) < 160 }
        guard near.count == 1, let line = near.first else { return e }
        return Element(role: e.role, label: e.label, value: e.value, frame: CGRect(x: line.x, y: line.y, width: line.w, height: line.h), ref: e.ref, raw: e.raw ?? e.frame)
    }
}

func exactLines(_ allAX: [Element], _ allOCR: [Line], pageTop: CGFloat? = nil) -> [Line] {
    // In a browser only the page counts: its toolbar and tabs are noise, and the header line has the title and address.
    var ax = placed(pageTop.map { top in allAX.filter { $0.frame.midY >= top } } ?? allAX, allOCR)
    var ocr = pageTop.map { top in allOCR.filter { CGFloat($0.center.y) >= top } } ?? allOCR
    // A dialog on top: what is behind it can't be read or reached, so only the dialog counts.
    if let marker = ax.last(where: { $0.role == "AXDialog" }) {
        let dialog = marker.frame.insetBy(dx: -4, dy: -4)
        ax = ax.filter { $0.role == "AXDialog" || (dialog.contains($0.frame) && descends($0.ref, from: marker.ref)) }
        ocr = ocr.filter { dialog.contains(CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h)) }
    }
    ax = ax.filter { $0.role != "AXDialog" }
    // Lines read off pixels carry "~": the app gave no exact words there, so a letter can be misread.
    func pixelRead(_ l: Line) -> Line { Line(t: "~ " + l.t, x: l.x, y: l.y, w: l.w, h: l.h) }
    guard ax.count >= 4 else { return ocr.map(pixelRead) }
    var out: [Line] = []
    var kept: [(String, CGRect)] = []
    // A field, box or radio already says its label, so the label's own text run beside it is skipped.
    let fieldish = ax.filter { inputRoles.contains($0.role) || $0.role == "AXCheckBox" || $0.role == "AXRadioButton" }
    func besideField(_ e: Element) -> Bool {
        let words = e.text.lowercased().trimmingCharacters(in: .whitespaces)
        return fieldish.contains { f in
            f.label.lowercased().hasPrefix(words) && !words.isEmpty && abs(f.frame.midY - e.frame.midY) < 60 && abs(f.frame.minX - e.frame.minX) < 400
        }
    }
    for e in ax {
        if e.role == "AXStaticText", besideField(e) { continue }
        let t = inputRoles.contains(e.role) || e.role == "AXCheckBox" || e.role == "AXRadioButton" ? e.display : e.text
        let words = t.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        // a link's or button's own words also sit in a text run inside it: one line, not two
        if words.isEmpty || kept.contains(where: { $0.0 == words && $0.1.insetBy(dx: -4, dy: -4).intersects(e.frame) }) { continue }
        kept.append((words, e.frame))
        out.append(Line(t: words, x: Int(e.frame.minX), y: Int(e.frame.minY), w: Int(e.frame.width), h: Int(e.frame.height)))
    }
    let covered = ax.map { $0.frame.insetBy(dx: -3, dy: -3) }
    for line in ocr where !covered.contains(where: { $0.contains(line.center) }) { out.append(pixelRead(line)) }
    return out.sorted { abs($0.y - $1.y) > 5 ? $0.y < $1.y : $0.x < $1.x }
}

let alarmPattern = try? NSRegularExpression(
    pattern: #"security check|verify (that )?you('|’)?re (a )?human|captcha|unusual activity|you('|’)?ve reached (the|your)|temporarily (restricted|limited|locked)|too many requests|access denied"#,
    options: [.caseInsensitive])

func alarmText(_ lines: [Line]) -> String? {
    guard let alarmPattern else { return nil }
    return lines.first { alarmPattern.firstMatch(in: $0.t, range: NSRange($0.t.startIndex..., in: $0.t)) != nil }.map { String($0.t.prefix(80)) }
}

// MARK: - Accessibility: exact labels, values and places, from the app itself

let actionRoles: Set<String> = ["AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox",
                                "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab", "AXComboBox",
                                "AXSlider", "AXDisclosureTriangle", "AXIncrementor"]
let textRoles: Set<String> = ["AXStaticText", "AXHeading"]
let inputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXIncrementor"]  // a number field is an incrementor
let fieldRoles: Set<String> = inputRoles.union(["AXCheckBox", "AXRadioButton", "AXPopUpButton"])
let browserNames = ["Firefox", "Safari", "Chrome", "Arc", "Edge", "Brave", "Opera", "Vivaldi", "Chromium", "Orion", "Zen"]

struct Element {
    let role: String
    let label: String
    let value: String
    let frame: CGRect
    let ref: AXUIElement
    /// The frame as the app reported it, before calibration: hit-testing through Accessibility uses this one.
    var raw: CGRect? = nil
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    var isAction: Bool { actionRoles.contains(role) }
    var text: String {
        if label.isEmpty { return value }
        if value.isEmpty || value == label { return label }
        return "\(label) = \(value)"
    }
    var kind: String { role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role }
    /// One line for a reader: the label kept short, so a field's value is never cut off behind a long question.
    var display: String {
        if role == "AXCheckBox" || role == "AXRadioButton" {
            return "\(value == "1" ? "[x]" : "[ ]") \(label.prefix(110))"
        }
        if inputRoles.contains(role) {
            let shown = label.replacingOccurrences(of: " Required question", with: " *")
            return "\(shown.prefix(70)) = \(value.isEmpty ? "(empty)" : "\"\(value.prefix(160))\"")"
        }
        return String(text.prefix(140))
    }
}

func axRaw(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func axString(_ element: AXUIElement, _ name: String) -> String {
    (axRaw(element, name) as? String) ?? ""
}

func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let raw = axRaw(element, name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
    return (raw as! AXUIElement)  // its type was checked on the line above
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    guard let p = axRaw(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
          let s = axRaw(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    (axRaw(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

/// The words inside an unlabeled link or button: its first static text, a few levels down.
func axInnerText(_ element: AXUIElement, depth: Int = 3) -> String {
    guard depth > 0 else { return "" }
    for child in axChildren(element).prefix(8) {
        if axString(child, kAXRoleAttribute) == "AXStaticText" {
            let value = axString(child, kAXValueAttribute)
            if !value.isEmpty { return value }
        }
        let inner = axInnerText(child, depth: depth - 1)
        if !inner.isEmpty { return inner }
    }
    return ""
}

func axApp(_ win: Win) -> AXUIElement {
    let app = AXUIElementCreateApplication(pid_t(win.pid))
    AXUIElementSetMessagingTimeout(app, 0.5)
    // Browsers and Electron apps build their accessibility tree only once an assistive tool asks for it:
    // VoiceOver's signal for browsers, Electron's own for the rest (other apps ignore it).
    if browserNames.contains(where: { win.app.contains($0) }) {
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    return app
}

/// The accessibility window behind a screen window: the one at the same place, else the focused one.
func axWindow(for win: Win) -> AXUIElement? {
    let app = axApp(win)
    let list = (axRaw(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    let same = list.first { w in
        axFrame(w).map { abs($0.minX - win.rect.minX) < 8 && abs($0.minY - win.rect.minY) < 8 } ?? false
    }
    return same ?? axElement(app, kAXFocusedWindowAttribute) ?? axElement(app, kAXMainWindowAttribute)
}

func element(_ node: AXUIElement, role: String, frame: CGRect) -> Element {
    var label = axString(node, kAXTitleAttribute)
    if label.isEmpty { label = axString(node, kAXDescriptionAttribute) }
    var value = axString(node, kAXValueAttribute)
    if value == "nan" { value = "" }
    if role == "AXIncrementor", value.isEmpty {  // Firefox keeps a number field's value in a child text
        value = ((axRaw(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [])
            .filter { axString($0, kAXRoleAttribute) == "AXStaticText" }.map { axString($0, kAXValueAttribute) }.joined()
    }
    if textRoles.contains(role), label.isEmpty {
        label = value
        value = ""
    }
    if label.isEmpty, value.isEmpty { label = axInnerText(node) }
    if label.isEmpty, inputRoles.contains(role) { label = axString(node, "AXPlaceholderValue") }
    if role == "AXCheckBox" || role == "AXRadioButton", let raw = axRaw(node, kAXValueAttribute) {
        value = ((raw as? NSNumber)?.intValue ?? 0) == 1 ? "1" : "0"  // checked state, not words
    }
    return Element(role: role, label: label, value: value, frame: frame, ref: node)
}

/// What a window shows that can be pressed, typed into or read, with exact words and places,
/// top to bottom. Parts scrolled out of view are skipped whole.
func elements(in win: Win, includeText: Bool, limit: Int = 400, offscreen: Bool = false) -> [Element] {
    guard let root = axWindow(for: win) else { return [] }
    let visible = win.rect.intersection(CGDisplayBounds(CGMainDisplayID()))
    // A search past the screen (fill, scroll --to) has to see the whole page, so it gets more time and nodes:
    // a cut-off search would count the 5th field of a long form wrongly.
    let deadline = now() + (offscreen ? 12 : 2.5)
    let maxVisited = offscreen ? 40_000 : 8000
    var out: [Element] = []
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let item = stack.popLast() {
        if out.count >= limit || visited >= maxVisited || now() > deadline { break }
        visited += 1
        let (node, depth) = item
        let frame = axFrame(node)
        if !offscreen, depth > 0, let frame, frame.width > 0, frame.height > 0, !frame.intersects(visible) { continue }
        let role = axString(node, kAXRoleAttribute)
        if let frame, frame.width > 40, frame.height > 40, role == "AXSheet" || axString(node, kAXSubroleAttribute) == "AXApplicationDialog" {
            out.append(Element(role: "AXDialog", label: "", value: "", frame: frame, ref: node))  // a marker: what is open on top
        }
        if actionRoles.contains(role) || (includeText && textRoles.contains(role)), let frame, frame.width >= 2, frame.height >= 2 {
            let found = element(node, role: role, frame: frame)
            if !found.text.isEmpty { out.append(found) }
            else if inputRoles.contains(role) {
              out.append(Element(role: role, label: "(unlabeled field)", value: "", frame: frame, ref: node))  // an empty field with no label is still a field
            }
            else if role == "AXButton" || role == "AXLink" || role == "AXMenuButton" || role == "AXPopUpButton" {
              // An icon with no words is still a control: it's listed by its help text, else as an unlabeled icon.
              let help = axString(node, kAXHelpAttribute)
              out.append(Element(role: role, label: help.isEmpty ? "(unlabeled icon \(role == "AXLink" ? "link" : "button"))" : help, value: "", frame: frame, ref: node))
            }
            if role == "AXStaticText" { continue }
        }
        if depth < 60 { for child in axChildren(node).reversed() { stack.append((child, depth + 1)) } }
    }
    return out.sorted { abs($0.frame.minY - $1.frame.minY) > 4 ? $0.frame.minY < $1.frame.minY : $0.frame.minX < $1.frame.minX }
}

/// A browser window's address, exactly as its address bar holds it.
func address(of win: Win) -> String? {
    guard browserNames.contains(where: { win.app.contains($0) }), let root = axWindow(for: win) else { return nil }
    if let document = axRaw(root, kAXDocumentAttribute) as? String, document.contains("://") { return document }
    let strip = CGRect(x: win.rect.minX, y: win.rect.minY, width: win.rect.width, height: 140)
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let item = stack.popLast(), visited < 500 {
        visited += 1
        let (node, depth) = item
        if depth > 0, let frame = axFrame(node), frame.width > 0, !frame.intersects(strip) { continue }
        let role = axString(node, kAXRoleAttribute)
        if role == "AXWebArea" { continue }  // the page itself, not the address bar
        if role == "AXTextField" || role == "AXComboBox" {
            let value = axString(node, kAXValueAttribute)
            if value.contains("."), !value.contains(" ") { return value }
        }
        if depth < 16 { for child in axChildren(node).reversed() { stack.append((child, depth + 1)) } }
    }
    return nil
}

/// Where typing would land in that window's app.
func focus(of win: Win) -> Element? {
    guard let node = axElement(axApp(win), kAXFocusedUIElementAttribute) else { return nil }
    let role = axString(node, kAXRoleAttribute)
    guard role != "AXWebArea", role != "AXWindow", let frame = axFrame(node) else { return nil }
    return element(node, role: role, frame: frame)
}

func targetWindow(_ app: String?) -> Win? {
    guard let app else { return workWindow(windows()) }
    return windowNamed(app, title: "")
}

/// A window by its app's name and, if given, words of its title: one on screen first, else a hidden or minimized
/// one, which Accessibility still lists (its id is 0: it isn't on screen).
func windowNamed(_ app: String, title: String) -> Win? {
    let wanted = { (name: String, heading: String) in
        name.localizedCaseInsensitiveContains(app) && (title.isEmpty || heading.localizedCaseInsensitiveContains(title))
    }
    if let onScreen = windows().first(where: { wanted($0.app, $0.title) }) { return onScreen }
    for running in NSWorkspace.shared.runningApplications where (running.localizedName ?? "").localizedCaseInsensitiveContains(app) {
        let axApplication = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(axApplication, 0.5)
        for node in (axRaw(axApplication, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            let heading = axString(node, kAXTitleAttribute)
            if wanted(running.localizedName ?? app, heading), let frame = axFrame(node) {
                return Win(app: running.localizedName ?? app, pid: Int(running.processIdentifier), title: heading, rect: frame)
            }
        }
    }
    return nil
}

/// How much of a window shows, 0 to 1: a grid of points over it, each counted where it is on a display and this
/// window is on top there. Also the apps whose windows are over the rest.
func shown(_ win: Win, _ wins: [Win]) -> (share: Double, over: [String]) {
    var hits = 0
    var over: [String] = []
    for i in 0..<16 {
        for j in 0..<16 {
            let p = CGPoint(x: win.rect.minX + (CGFloat(i) + 0.5) * win.rect.width / 16, y: win.rect.minY + (CGFloat(j) + 0.5) * win.rect.height / 16)
            var displays: UInt32 = 0
            _ = CGGetDisplaysWithPoint(p, 0, nil, &displays)
            guard displays > 0, let top = windowAt(p, wins) else { continue }
            if top.id == win.id { hits += 1 } else if !over.contains(top.app) { over.append(top.app) }
        }
    }
    return (Double(hits) / 256, over)
}

/// Elements whose words match, exact ones first, then pressable before plain text.
/// Whether a click at the element's centre lands on it: when something is in front of it there (a browser's toolbar
/// over a scrolled page, a sticky header, a dialog), Accessibility finds that other element at the point instead.
func reachable(_ item: Element, pid: Int) -> Bool {
    var hit: AXUIElement?
    let f0 = item.raw ?? item.frame
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid_t(pid)), Float(f0.midX), Float(f0.midY), &hit) == .success,
          var node = hit else { return true }
    for _ in 0..<10 {  // the same element, by role and frame: a browser can hand out a fresh object for it after a re-render
        if CFEqual(node, item.ref) { return true }
        if axString(node, kAXRoleAttribute) == item.role, let f = axFrame(node),
           abs(f.minX - f0.minX) < 2, abs(f.minY - f0.minY) < 2, abs(f.width - f0.width) < 2, abs(f.height - f0.height) < 2 { return true }
        guard let parent = axElement(node, kAXParentAttribute) else { return false }
        node = parent
    }
    return false
}

func matches(_ needle: String, in win: Win) -> [Element] {
    var all = elements(in: win, includeText: true)
    if all.count < 3 {  // an app may build its accessibility tree on the first ask
        usleep(400_000)
        all = elements(in: win, includeText: true)
    }
    if let marker = all.last(where: { $0.role == "AXDialog" }) {
        let dialog = marker.frame.insetBy(dx: -4, dy: -4)  // behind an open dialog nothing can be pressed
        all = all.filter { $0.role == "AXDialog" || (dialog.contains($0.frame) && descends($0.ref, from: marker.ref)) }
    }
    all = all.filter { $0.role != "AXDialog" }
    // Positions are corrected from the same elements that can be clicked (a dialog alone when one is open), exactly as
    // reading does, so a click lands where read says. Mixed with the page behind, a dialog's own offset was thrown out.
    all = placed(all, savedLines())
    let n = needle.lowercased()
    // A field is found by its label, never by what someone typed into it.
    func words(_ e: Element) -> String { inputRoles.contains(e.role) ? e.label : e.text }
    let exact = all.filter { $0.label.lowercased() == n || (!inputRoles.contains($0.role) && $0.value.lowercased() == n) }
    let partial = all.filter { words($0).lowercased().contains(n) }
    var seen = Set<String>()
    return (exact.filter(\.isAction) + exact.filter { !$0.isAction } + partial.filter(\.isAction) + partial.filter { !$0.isAction })
        .filter { seen.insert("\($0.frame)").inserted }
}

func offersPress(_ node: AXUIElement) -> Bool {
    var names: CFArray?
    return AXUIElementCopyActionNames(node, &names) == .success && ((names as? [String]) ?? []).contains(kAXPressAction as String)
}

/// The nearest pressable element at or above a text, for `press`: a control, or anything the app says
/// can be pressed (a page's clickable text or row).
func pressable(_ found: Element) -> AXUIElement? {
    var node: AXUIElement? = found.ref
    for _ in 0..<5 {
        guard let current = node else { return nil }
        if actionRoles.contains(axString(current, kAXRoleAttribute)) || offersPress(current) { return current }
        node = axElement(current, kAXParentAttribute)
    }
    return nil
}

func clockTime(_ t: Double) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter.string(from: Date(timeIntervalSince1970: t))
}

func ago(_ t: Double) -> String {
    guard t > 0 else { return "never" }
    let s = max(0, now() - t)
    return s < 60 ? "\(Int(s))s ago" : s < 3600 ? "\(Int(s / 60))m ago" : "\(Int(s / 3600))h ago"
}

/// The block Claude reads with each message and after each action.
/// Where a browser page is scrolled to, from the page's top-level blocks: "top of the page, more below", "page 40% down"
/// or "end of the page". nil for other apps or a page that fits.
func pagePlace(of win: Win) -> String? {
    guard let page = webArea(in: win), let view = axFrame(page) else { return nil }
    let frames = axChildren(page).compactMap(axFrame).filter { $0.height > 0 }
    guard let top = frames.map(\.minY).min(), let bottom = frames.map(\.maxY).max() else { return nil }
    let travel = bottom - top - view.height
    guard travel > 40 else { return nil }
    let done = max(0, min(1, (view.minY - top) / travel))
    if done < 0.03 { return "top of the page, more below" }
    if done > 0.97 { return "end of the page" }
    return "page \(Int(done * 100))% down"
}

func contextText(work: Win?, front: Win?, lines: [Line], changedAt: Double, userAt: Double, alarm: String?, paused: String?,
                 address: String? = nil, typing: Element? = nil, scrolled: String? = nil) -> String {
    var out = "[screen \(clockTime(now()))] "
    if let paused { return out + "paused: \(paused). Nothing is captured meanwhile.\n" }
    out += work.map { "\($0.app): \"\($0.title)\"" } ?? "no window"
    if let address { out += " · address \(address)" }
    if let front, front.app != work?.app {
        out += " · in front: \(front.app)"
        if let work, case let share = shown(work, windows()).share, share < 0.97 { out += " · \(Int(share * 100))% of \(work.app) shows" }
    }
    out += " · last change \(ago(changedAt))"
    if userAt > 0, now() - userAt < 120 { out += " · the person moved the mouse \(ago(userAt))" }
    let at = pointer()
    out += " · pointer \(Int(at.x)),\(Int(at.y))"
    if ghostMode() { let g = ghostSpot(); out += " · AI cursor \(Int(g.x)),\(Int(g.y))" }
    if let scrolled { out += " · \(scrolled)" }
    out += "\n"
    if let typing {
        let holds = typing.value.isEmpty ? "empty" : "holds \"\(typing.value.prefix(80))\""
        out += inputRoles.contains(typing.role)
            ? "Typing in \(work?.app ?? "it") goes to: \(typing.kind) \"\(typing.label.prefix(60))\" at \(Int(typing.center.x)),\(Int(typing.center.y)), \(holds)\n"
            : "Focus in \(work?.app ?? "it"): \(typing.kind) \"\(typing.label.prefix(60))\"\n"
    }
    if let alarm { out += "ALARM on screen: \"\(alarm)\". Stop and tell the person.\n" }
    if let work, !selfApp.isEmpty, work.app == selfApp {
        return out + "Only this terminal is on screen; no other window is open in front of the person.\n"
    }
    var budget = 4500
    var shown = 0
    if !lines.isEmpty { out += "In view, top to bottom (x,y: where to click, in screen points; ~ = read off pixels, may be inexact):\n" }
    for line in lines {
        // Long text wraps onto more rows instead of being cut; only beyond 600 characters does a line end in "…".
        var words = String(line.t.prefix(600)) + (line.t.count > 600 ? "…" : "")
        var parts: [String] = []
        while words.count > 110 {
            let head = words.prefix(110)
            let cut = head.lastIndex(of: " ").map { words.distance(from: words.startIndex, to: $0) } ?? 110
            parts.append(String(words.prefix(cut)))
            words = String(words.dropFirst(cut)).trimmingCharacters(in: .whitespaces)
        }
        parts.append(words)
        let pad = String(repeating: " ", count: "\(Int(line.center.x)),\(Int(line.center.y))".count + 4)
        let row = "  \(Int(line.center.x)),\(Int(line.center.y))  " + parts.joined(separator: "\n" + pad) + "\n"
        if row.count > budget { break }
        budget -= row.count
        shown += 1
        out += row
    }
    if lines.count > shown { out += "  … \(lines.count - shown) more lines: eyes read\n" }
    return out
}

// MARK: - The AI cursor on screen

/// A small orange arrow with an "AI" tag, tip at the view's top-left corner.
final class GhostArrow: NSView {
    var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor(calibratedRed: 1, green: 0.43, blue: 0.08, alpha: 1)
        let tip = CGPoint(x: 3, y: 3)
        let shape: [CGPoint] = [(0, 0), (0, 19), (4.5, 15), (7.6, 22.2), (10.6, 20.9), (7.6, 14), (13.6, 14)]
            .map { CGPoint(x: tip.x + $0.0 * (pressed ? 0.88 : 1), y: tip.y + $0.1 * (pressed ? 0.88 : 1)) }
        let arrow = NSBezierPath()
        arrow.move(to: shape[0])
        for point in shape.dropFirst() { arrow.line(to: point) }
        arrow.close()
        arrow.lineJoinStyle = .round
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        accent.setFill()
        arrow.fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        NSColor.white.setStroke()
        arrow.lineWidth = 1.5
        arrow.stroke()
        let tag = NSRect(x: 15, y: 20, width: 18, height: 12)
        accent.setFill()
        NSBezierPath(roundedRect: tag, xRadius: 3, yRadius: 3).fill()
        NSAttributedString(string: "AI", attributes: [.font: NSFont.systemFont(ofSize: 8.5, weight: .heavy), .foregroundColor: NSColor.white])
            .draw(at: CGPoint(x: 17.6, y: 20.6))
    }
}

/// The watcher's window for the AI cursor: it follows ghost.json, which actions write as they move.
@MainActor
final class GhostCursor {
    let size = CGSize(width: 36, height: 36)
    var panel: NSPanel?
    var arrow: GhostArrow?
    var shownTs = 0.0

    func update() {
        guard ghostMode(), fm.fileExists(atPath: file("ghost.json")) else { panel?.orderOut(nil); return }
        guard let o = load("ghost.json") as? [String: Any], let x = o["x"] as? Double, let y = o["y"] as? Double else { return }
        let ts = o["ts"] as? Double ?? 0
        // Shown while eyes acts and for a few seconds after, then put away: one AI cursor on screen, never a parked one.
        if now() - ts > 4 { panel?.orderOut(nil); return }
        if ts == shownTs, panel?.isVisible == true { return }
        shownTs = ts
        if panel == nil { build() }
        let height = NSScreen.screens.first?.frame.height ?? 0
        panel?.setFrameOrigin(NSPoint(x: x - 3, y: height - y - size.height + 3))
        arrow?.pressed = o["down"] as? Bool ?? false
        panel?.orderFrontRegardless()
    }

    func build() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = GhostArrow(frame: NSRect(origin: .zero, size: size))
        p.contentView = view
        panel = p
        arrow = view
        screen.loadedAt = 0  // the capture filter is rebuilt with this window in it, and so leaves it out
    }
}

// MARK: - Watching

@MainActor
func watch(fps: Double) async {
    let period = 1 / max(0.2, min(fps, 4))
    save("pid", Data(String(getpid()).utf8))
    var previousGrey: [UInt8] = []
    var lines: [Line] = []
    var events: [[String: Any]] = []
    var lastApp = "", lastTitle = ""
    var lastPointer: CGPoint?
    var changedAt = 0.0, ocrAt = 0.0, userAt = 0.0
    var alarm: String?
    var failures = 0
    var workAddress: String?
    var addressKey = ""
    var addressAt = 0.0
    let ghost = GhostCursor()
    var axSeen: [Element] = []
    var axTop: CGFloat?
    var axKey = ""
    // The AI cursor moves at 60 Hz even while a frame is being read.
    let ghostTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in MainActor.assumeIsolated { ghost.update() } }
    RunLoop.main.add(ghostTimer, forMode: .common)
    func note(_ kind: String, _ detail: String) {
        events.append(["ts": now(), "k": kind, "d": detail])
        if events.count > 12 { events.removeFirst(events.count - 12) }
    }
    while true {
        let start = now()
        if fm.fileExists(atPath: file("stop")) { break }
        let lease = modified("lease")
        if lease > 0, start - lease > 900 { break }  // nobody has asked for 15 minutes
        let forced = fm.fileExists(atPath: file("tick"))
        let wins = windows()
        let front = wins.first
        if let front {
            if front.app != lastApp {
                if !lastApp.isEmpty { note("app", "\(lastApp) → \(front.app)") }
                lastApp = front.app
                lastTitle = front.title
            } else if front.title != lastTitle, !front.title.isEmpty {
                note("page", "\(front.app): \(front.title)")
                lastTitle = front.title
            }
        }
        let work = workWindow(wins)
        let at = pointer()
        if let lastPointer, hypot(at.x - lastPointer.x, at.y - lastPointer.y) > 3, start - modified("actions.jsonl") > 3 { userAt = start }
        lastPointer = at
        var paused: String?
        if let front, privateApps.contains(front.app) { paused = "\(front.app) is in front" }
        else if fm.fileExists(atPath: file("paused")) { paused = "paused by the person" }
        if paused == nil {
            do {
                let image = try await screen.shot()
                failures = 0
                let (thumb, grey) = thumbnail(image)
                var changed = previousGrey.count != grey.count
                if !changed {
                    var differing = 0
                    for i in 0..<grey.count where abs(Int(grey[i]) - Int(previousGrey[i])) > 18 { differing += 1 }
                    changed = Double(differing) / Double(grey.count) > 0.002
                }
                previousGrey = grey
                save("thumb.json", thumb)
                if changed || forced {
                    saveJPEG(image, "latest.jpg", width: Int(CGDisplayBounds(CGMainDisplayID()).width))  // one image pixel per screen point
                    if changed { changedAt = start }
                }
                if forced || ocrAt == 0 || (changed && start - ocrAt > 1) || (work.map { "\($0.app)|\($0.title)" } ?? "") != axKey {
                    let frame = image
                    let target = work
                    async let pixels = Task.detached { recognize(frame, accurate: true) }.value
                    async let exact = Task.detached { target.map { elements(in: $0, includeText: true, limit: 600) } ?? [] }.value
                    async let top = Task.detached { target.flatMap(pageTop(of:)) }.value
                    lines = await pixels
                    axSeen = await exact
                    axTop = await top
                    axKey = work.map { "\($0.app)|\($0.title)" } ?? ""
                    ocrAt = now()
                    save("ocr.json", encode(["ts": ocrAt, "lines": lines.map(\.json)]))
                    // Words in a field are the person's (or our) own typing, never the page asking for a check.
                    let fieldFrames = axSeen.filter { inputRoles.contains($0.role) }.map(\.frame)
                    let found = alarmText(linesOf(nil, lines, wins).filter { l in !fieldFrames.contains { $0.contains(l.center) } })
                    if let found, found != alarm { note("alarm", found) }
                    alarm = found
                }
            } catch {
                failures += 1
                if failures == 1 || failures % 60 == 0 { note("error", "capture failed: \(error.localizedDescription)") }
            }
        } else {
            previousGrey = []
            lines = []
            alarm = nil
            save("thumb.json", encode(["w": 1, "h": 1, "rgb": "AAAA"]))
            try? fm.removeItem(atPath: file("latest.jpg"))
        }
        var typing: Element?
        if paused == nil, let work {
            // The address bar is read again when the page changes, or every 5 seconds.
            let key = "\(work.app)|\(work.title)"
            if key != addressKey || start - addressAt > 5 || forced {
                workAddress = address(of: work)
                addressKey = key
                addressAt = start
            }
            typing = focus(of: work)
        }
        save("context.txt", Data(contextText(work: work, front: front, lines: linesOf(work, exactLines(axSeen, lines, pageTop: axTop), wins), changedAt: changedAt,
                                             userAt: userAt, alarm: alarm, paused: paused,
                                             address: paused == nil ? workAddress : nil, typing: typing,
                                             scrolled: paused == nil ? work.flatMap(pagePlace(of:)) : nil).utf8))
        let size = CGDisplayBounds(CGMainDisplayID()).size
        var state: [String: Any] = [:]
        state["ts"] = now()
        state["paused"] = orNull(paused)
        state["alarm"] = orNull(alarm)
        state["screen"] = ["w": Int(size.width), "h": Int(size.height)]
        state["front"] = front.map { $0.json as Any } ?? NSNull()
        state["work"] = work.map { $0.json as Any } ?? NSNull()
        state["cursor"] = ["x": Int(at.x), "y": Int(at.y)]
        state["changedAt"] = changedAt
        state["ocrAt"] = ocrAt
        state["userAt"] = userAt
        state["events"] = events
        state["actions"] = recentActions(6)
        save("state.json", encode(state))
        if forced { try? fm.removeItem(atPath: file("tick")) }
        while now() - start < period, !fm.fileExists(atPath: file("tick")) {
            try? await Task.sleep(nanoseconds: 16_000_000)  // frees the main thread, so the AI cursor's timer runs
        }
    }
    try? fm.removeItem(atPath: file("pid"))
}

/// One capture without the watcher: the picture, its text and the summary.
@MainActor
func snap() async {
    do {
        let image = try await screen.shot()
        saveJPEG(image, "latest.jpg", width: Int(CGDisplayBounds(CGMainDisplayID()).width))  // one image pixel per screen point
        let lines = recognize(image, accurate: true)
        save("ocr.json", encode(["ts": now(), "lines": lines.map(\.json)]))
        let wins = windows()
        let work = workWindow(wins)
        let exact = work.map { elements(in: $0, includeText: true, limit: 600) } ?? []
        save("context.txt", Data(contextText(work: work, front: wins.first, lines: linesOf(work, exactLines(exact, lines, pageTop: work.flatMap(pageTop(of:))), wins), changedAt: now(),
                                             userAt: 0, alarm: alarmText(linesOf(nil, lines, wins)), paused: nil,
                                             address: work.flatMap(address(of:)), typing: work.flatMap(focus(of:))).utf8))
    } catch {
        die("eyes: capture failed (\(error.localizedDescription)). Allow Screen Recording for your terminal app: System Settings > Privacy & Security > Screen & System Audio Recording")
    }
}

func waitFor(pattern: String?, change: Bool, app: String?, timeout: Double) {
    let start = now()
    let changedBefore = (load("state.json") as? [String: Any])?["changedAt"] as? Double ?? 0
    let regex = pattern.flatMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    if pattern != nil, regex == nil { die("eyes: bad pattern", 2) }
    while now() - start < timeout {
        touch("lease")
        let state = load("state.json") as? [String: Any]
        if change, let changed = state?["changedAt"] as? Double, changed > changedBefore { print("changed"); exit(0) }
        if let app, let work = state?["work"] as? [String: Any], (work["app"] as? String) == app { print("in front: \(app)"); exit(0) }
        if let regex {
            for line in linesOf(nil, savedLines(), windows())
            where regex.firstMatch(in: line.t, range: NSRange(line.t.startIndex..., in: line.t)) != nil {
                print("\(Int(line.center.x)),\(Int(line.center.y))  \(line.t)")
                exit(0)
            }
        }
        usleep(300_000)
    }
    die("eyes: nothing yet after \(Int(timeout))s", 1)
}

// MARK: - Hearing

/// Runs a tool found on PATH: its exit status and what it printed (its stderr is dropped).
@discardableResult
func runTool(_ command: [String], in folder: String? = nil, errors: Bool = false) -> (status: Int32, out: String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = command
    if let folder { task.currentDirectoryURL = URL(fileURLWithPath: folder) }
    let pipe = Pipe()
    task.standardOutput = pipe
    if errors { task.standardError = pipe } else { task.standardError = FileHandle.nullDevice }
    task.standardInput = FileHandle.nullDevice
    do { try task.run() } catch { return (127, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return (task.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// The output volume and whether it's muted, as "44,false" ("missing value,false" on an output with no volume).
func volumeSettings() -> String? {
    let text = runTool(["osascript", "-e", "set s to get volume settings",
                        "-e", "return ((output volume of s) as text) & \",\" & ((output muted of s) as text)"]).out
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return text.contains(",") ? text : nil
}

func setVolume(_ level: Int?, muted: Bool) {
    let volume = level.map { ["-e", "set volume output volume \($0)"] } ?? []
    runTool(["osascript"] + volume + ["-e", "set volume output muted \(muted)"])
}

/// The speakers silent for a recording (or at 15% where muting silences the capture too). What they were set to
/// waits in a file until restoreVolume() puts it back, so a run that was killed is put right by the next one.
func quietSpeakers(mute: Bool) {
    if !fm.fileExists(atPath: file("volume-before")), let before = volumeSettings() { save("volume-before", Data(before.utf8)) }
    if mute { setVolume(nil, muted: true) } else { setVolume(15, muted: false) }
}

func restoreVolume() {
    guard let before = try? String(contentsOfFile: file("volume-before"), encoding: .utf8) else { return }
    let parts = before.split(separator: ",")
    setVolume(parts.first.flatMap { Int($0) }, muted: parts.last == "true")
    try? fm.removeItem(atPath: file("volume-before"))
}

/// Takes what a stream hands out: a small frame every `every` seconds, and all of its sound into a file.
final class Recorder: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "eyes.video")
    let every: Double
    let soundURL: URL
    let began = now()
    let pictures = CIContext()
    var frames: [(t: Double, image: CGImage)] = []
    var lastFrame = -Double.infinity
    var sound: AVAudioFile?
    var peak: Float = 0  // the loudest sample, 0 to 1

    init(every: Double, soundURL: URL) {
        self.every = every
        self.soundURL = soundURL
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let t = now() - began
        switch type {
        case .screen:
            // A frame that didn't change carries no picture, and is skipped.
            guard t - lastFrame >= every, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
            let full = CIImage(cvPixelBuffer: pixels)
            let scale = 360 / max(1, full.extent.width)
            let small = full.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let image = pictures.createCGImage(small, from: small.extent) else { return }
            frames.append((t, image))
            lastFrame = t
        case .audio:
            guard let description = CMSampleBufferGetFormatDescription(buffer),
                  let basics = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                  let format = AVAudioFormat(streamDescription: basics) else { return }
            let count = AVAudioFrameCount(CMSampleBufferGetNumSamples(buffer))
            guard count > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return }
            pcm.frameLength = count  // first: it sizes the buffers the copy fills, and the copy fails on empty ones
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(count), into: pcm.mutableAudioBufferList) == noErr else { return }
            if sound == nil {
                var settings = format.settings
                settings[AVLinearPCMIsNonInterleaved] = false  // a file is always interleaved; asking otherwise only logs a warning
                sound = try? AVAudioFile(forWriting: soundURL, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            try? sound?.write(from: pcm)
            if let samples = pcm.floatChannelData?[0] { for i in 0..<Int(count) { peak = max(peak, abs(samples[i])) } }
        default:
            return
        }
    }
}

/// Records one window's app for `seconds`: its picture (the window's frame, the app's own windows only, so
/// whatever covers it stays out) and its sound alone.
func record(_ win: Win, seconds: Double, every: Double, soundURL: URL) async throws -> Recorder {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let centre = CGPoint(x: win.rect.midX, y: win.rect.midY)
    guard let display = content.displays.first(where: { $0.frame.contains(centre) }) ?? content.displays.first,
          let app = content.applications.first(where: { Int($0.processID) == win.pid }) else {
        throw failure("\(win.app) has no window on screen to record")
    }
    let area = win.rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        .intersection(CGRect(origin: .zero, size: display.frame.size))
    guard area.width >= 64, area.height >= 64 else { throw failure("\(win.app)'s window is off screen") }
    let config = SCStreamConfiguration()
    config.sourceRect = area
    config.width = Int(area.width)  // one pixel a point
    config.height = Int(area.height)
    config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
    config.showsCursor = false
    config.capturesAudio = true
    let recorder = Recorder(every: every, soundURL: soundURL)
    let stream = SCStream(filter: SCContentFilter(display: display, including: [app], exceptingWindows: []), configuration: config, delegate: nil)
    try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
    try stream.addStreamOutput(recorder, type: .audio, sampleHandlerQueue: recorder.queue)
    try await stream.startCapture()
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    try await stream.stopCapture()
    recorder.queue.sync { recorder.sound = nil }  // closes the sound file
    return recorder
}

/// The frames tiled four across on one picture, each marked with its time in the clip.
func frameSheet(_ frames: [(t: Double, image: CGImage)], name: String = "video.jpg",
                label: (Double) -> String = { String(format: "%d:%04.1f", Int($0) / 60, $0.truncatingRemainder(dividingBy: 60)) }) {
    guard let first = frames.first?.image else { return }
    let cols = min(4, frames.count), rows = (frames.count + cols - 1) / cols, gap = 8
    let w = first.width, h = first.height
    let width = cols * w + (cols - 1) * gap, height = rows * h + (rows - 1) * gap
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
    ctx.setFillColor(CGColor(gray: 0.15, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white,
                                                .backgroundColor: NSColor(calibratedRed: 1, green: 0.25, blue: 0.1, alpha: 0.85)]
    for (i, frame) in frames.enumerated() {
        let x = (i % cols) * (w + gap), y = height - (i / cols) * (h + gap) - h  // drawing runs up from the bottom-left
        ctx.draw(frame.image, in: CGRect(x: x, y: y, width: w, height: h))
        NSAttributedString(string: " \(label(frame.t)) ", attributes: attrs).draw(at: CGPoint(x: x + 4, y: y + h - 22))
    }
    NSGraphicsContext.restoreGraphicsState()
    if let sheet = ctx.makeImage() { saveJPEG(sheet, name, width: width) }
}

/// A time as m:ss, or h:mm:ss past an hour.
func stamp(_ t: Double) -> String {
    let s = Int(t)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// YouTube's json3 captions as lines with their start: each event's pieces of text joined.
func captionLines(_ path: String) -> [(t: Double, text: String)] {
    guard let data = fm.contents(atPath: path), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let events = root["events"] as? [[String: Any]] else { return [] }
    return events.compactMap { event -> (t: Double, text: String)? in
        let text = ((event["segs"] as? [[String: Any]]) ?? []).compactMap { $0["utf8"] as? String }.joined()
            .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let ms = event["tStartMs"] as? Double else { return nil }
        return (ms / 1000, text)
    }
}

/// whisper-cli's lines, "[00:01:02.500 --> 00:01:05.000]  words", as lines with their start.
func whisperLines(_ out: String) -> [(t: Double, text: String)] {
    out.split(separator: "\n").compactMap { line -> (t: Double, text: String)? in
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let clock = line[line.index(after: line.startIndex)..<close].prefix(12).split(separator: ":").compactMap { Double($0) }
        let text = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard clock.count == 3, !text.isEmpty else { return nil }
        return (clock[0] * 3600 + clock[1] * 60 + clock[2], text)
    }
}

/// The lines as paragraphs of about 30 seconds, each opening with its time, under the video's chapter titles.
func paragraphs(_ lines: [(t: Double, text: String)], chapters: [(t: Double, title: String)]) -> String {
    var out = "", words: [String] = [], start = 0.0, next = 0
    func endParagraph() {
        if !words.isEmpty { out += "[\(stamp(start))] \(words.joined(separator: " "))\n\n" }
        words = []
    }
    for line in lines {
        while next < chapters.count, chapters[next].t <= line.t {
            endParagraph()
            out += "## \(stamp(chapters[next].t)) \(chapters[next].title)\n\n"
            next += 1
        }
        if !words.isEmpty, line.t - start >= 30 { endParagraph() }
        if words.isEmpty { start = line.t }
        words.append(line.text)
    }
    endParagraph()
    return out
}

/// A whole video from its address (YouTube, or any site yt-dlp knows) in minutes rather than its length: its
/// captions, else whisper from its sound, as a timed transcript under its chapters, and a frame at each change of
/// picture on sheets of 12. Only the video file is deleted; the rest stays in videos/<id> until `eyes off`.
func study(_ url: String) {
    for tool in ["yt-dlp", "ffmpeg"] where runTool(["which", tool]).status != 0 { die("eyes: video URL needs \(tool): brew install yt-dlp ffmpeg", 1) }
    print("eyes: fetching \(url) (an hour of video takes a few minutes)")
    // 720p at most, H.264 first (the fastest to read frames from); captions as json3, English or its original.
    let got = runTool(["yt-dlp", "--no-playlist", "--no-progress", "--ignore-errors",
                       "-f", "bv*[height<=720][vcodec^=avc1]+ba/bv*[height<=720]+ba/b[height<=720]/b", "--merge-output-format", "mkv",
                       "--write-info-json", "--write-subs", "--write-auto-subs", "--sub-langs", "en.*", "--sub-format", "json3",
                       "-P", file("videos"), "-o", "%(id)s/video.%(ext)s", "--print", "after_move:filepath", url], errors: true)
    let said = got.out.split(separator: "\n").map(String.init)
    guard let video = said.last(where: { $0.hasPrefix("/") }), fm.fileExists(atPath: video) else {
        die("eyes: yt-dlp couldn't fetch it: \(said.last(where: { $0.hasPrefix("ERROR") }) ?? said.last ?? "exit \(got.status)")", 1)
    }
    let folder = (video as NSString).deletingLastPathComponent, id = (folder as NSString).lastPathComponent
    let info = fm.contents(atPath: folder + "/video.info.json").flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let title = info["title"] as? String ?? url, channel = info["channel"] as? String ?? info["uploader"] as? String ?? "?"
    let duration = info["duration"] as? Double ?? 0
    let chapters = ((info["chapters"] as? [[String: Any]]) ?? []).compactMap { c -> (t: Double, title: String)? in
        guard let t = c["start_time"] as? Double, let name = c["title"] as? String else { return nil }
        return (t, name)
    }
    for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix("sheet-") { try? fm.removeItem(atPath: folder + "/" + name) }
    try? fm.removeItem(atPath: folder + "/frames")  // a run before this one
    try? fm.createDirectory(atPath: folder + "/frames", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    // The words: captions a person wrote first, then the original's automatic ones, then English, else whisper.
    let manual = Set(((info["subtitles"] as? [String: Any]) ?? [:]).keys)
    let tracks = ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("video.") && $0.hasSuffix(".json3") }.sorted()
    let language = { (name: String) in String(name.dropFirst(6).dropLast(6)) }  // video.en-orig.json3: en-orig
    let track = tracks.first { manual.contains(language($0)) } ?? tracks.first { language($0).hasSuffix("-orig") }
        ?? tracks.first { language($0) == "en" } ?? tracks.first
    var lines = track.map { captionLines(folder + "/" + $0) } ?? []
    var source = "its captions"
    if lines.isEmpty {
        let model = file("models/ggml-small.bin")
        if runTool(["which", "whisper-cli"]).status == 0, fm.fileExists(atPath: model) {
            print("eyes: no captions; whisper is transcribing its sound")
            let wav = folder + "/sound.wav"
            let converted = runTool(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", video, "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav])
            if converted.status == 0 { lines = whisperLines(runTool(["whisper-cli", "-m", model, "-l", "auto", "-np", "-f", wav]).out) }
            try? fm.removeItem(atPath: wav)
            source = "whisper, from its sound"
        } else {
            source = "none: no captions, and whisper isn't set up (README, Requirements)"
        }
    }
    var header = "# \(title)\n\n\(channel) · \(stamp(duration)) · \(url)\n\n"
    if let about = info["description"] as? String, !about.isEmpty { header += "Description:\n\(about.prefix(1500))\n\n" }
    save("videos/\(id)/transcript.md", Data((header + "Transcript (\(source)):\n\n" + paragraphs(lines, chapters: chapters)).utf8))

    // A frame at each change of picture, at least every 90 s and no closer than `gap`, from keyframes only (an hour
    // takes about a minute). ffmpeg writes each one's time to times.txt, in the order of the files.
    print("eyes: picking frames")
    let gap = max(5, Int(duration / 150))
    let pick = "gt(isnan(prev_selected_t)+gte(t-prev_selected_t,90)+gt(scene,0.1)*gte(t-prev_selected_t,\(gap)),0)"
    let cut = runTool(["ffmpeg", "-nostdin", "-loglevel", "error", "-skip_frame", "nokey", "-i", video, "-an",
                       "-vf", "select='\(pick)',metadata=mode=print:file=times.txt,scale='min(1280,iw)':-2",
                       "-fps_mode", "vfr", "-q:v", "4", "frames/%04d.jpg"], in: folder, errors: true)
    if cut.status != 0 { print("eyes: ffmpeg couldn't read its frames: \(cut.out.suffix(300))") }
    let times = ((try? String(contentsOfFile: folder + "/times.txt", encoding: .utf8)) ?? "").split(separator: "\n")
        .filter { $0.hasPrefix("frame:") }
        .compactMap { $0.components(separatedBy: "pts_time:").last.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }
    var frames: [(t: Double, image: CGImage)] = []
    for (i, t) in times.enumerated() {
        let from = folder + String(format: "/frames/%04d.jpg", i + 1)
        let to = folder + "/frames/\(stamp(t).replacingOccurrences(of: ":", with: "-")).jpg"  // named by its time
        guard (try? fm.moveItem(atPath: from, toPath: to)) != nil,
              let picture = CGImageSourceCreateWithURL(URL(fileURLWithPath: to) as CFURL, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(picture, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                           kCGImageSourceThumbnailMaxPixelSize: 400] as CFDictionary) else { continue }
        frames.append((t, small))
    }
    var sheets: [String] = []
    for first in stride(from: 0, to: frames.count, by: 12) {
        let part = Array(frames[first..<min(first + 12, frames.count)])
        let name = String(format: "sheet-%02d.jpg", sheets.count + 1)
        frameSheet(part, name: "videos/\(id)/\(name)", label: stamp)
        sheets.append("\(folder)/\(name)  \(stamp(part[0].t))–\(stamp(part[part.count - 1].t))")
    }
    for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] where name.hasPrefix("video.") || name == "times.txt" {
        try? fm.removeItem(atPath: folder + "/" + name)  // the video, its captions and details: what's kept is above
    }
    logAction("video", "the whole of \(url)")
    print("video: \(title) · \(channel) · \(stamp(duration)) (the file itself is deleted)")
    if !chapters.isEmpty { print("chapters: " + chapters.map { "\(stamp($0.t)) \($0.title)" }.joined(separator: " · ")) }
    print("transcript: \(folder)/transcript.md (\(source), \(lines.count) lines)")
    print("frames: \(frames.count) in \(folder)/frames, each named by its time (12-30.jpg is 12:30), on \(sheets.count) sheets of 12:")
    for sheet in sheets { print("  \(sheet)") }
}

// MARK: - Commands

var args = Array(CommandLine.arguments.dropFirst())
let command = args.isEmpty ? "summary" : args.removeFirst()

func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

func point(_ list: [String], _ index: Int) -> CGPoint? {
    guard list.count >= index + 2, let x = Double(list[index]), let y = Double(list[index + 1]) else { return nil }
    return CGPoint(x: x, y: y)
}

let pressRoles: Set<String> = ["AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTab", "AXMenuItem", "AXPopUpButton",
                                "AXMenuButton", "AXDisclosureTriangle"]

func failure(_ message: String) -> NSError { NSError(domain: "eyes", code: 7, userInfo: [NSLocalizedDescriptionKey: message]) }

/// Gives a field keyboard focus through Accessibility: no pointer, no click.
func focusField(_ node: AXUIElement) -> Bool {
    AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
}

/// Puts text into the focused field the way a person pastes it, so a web page's own input events fire,
/// then gives the person their clipboard back.
func pasteText(_ text: String) {
    let board = NSPasteboard.general
    let saved = board.string(forType: .string)
    board.clearContents()
    board.setString(text, forType: .string)
    key("cmd+a")
    key("cmd+v")
    usleep(250_000)
    board.clearContents()
    if let saved { board.setString(saved, forType: .string) }
}

/// Browsers drop keys sent to them while another app is in front, so typing borrows the front for a moment:
/// the target app comes forward (the pointer stays where the person left it), the keys go in, and the app
/// that was in front comes back. Returns that app, to give back.
func borrowFront(_ pid: Int) throws -> NSRunningApplication? {
    let previous = frontApp()
    if previous?.processIdentifier == pid_t(pid) { return nil }
    guard let target = NSRunningApplication(processIdentifier: pid_t(pid)) else { throw failure("that app isn't running") }
    target.activate()
    for _ in 0..<25 where frontApp()?.processIdentifier != pid_t(pid) { usleep(20_000) }
    // Keys from here go to whatever is in front, and that may be a terminal: none go unless the target came forward.
    guard frontApp()?.processIdentifier == pid_t(pid) else {
        throw failure("\(target.localizedName ?? "the app") didn't come forward, so no keys were sent")
    }
    usleep(60_000)
    return previous
}

func giveBack(_ previous: NSRunningApplication?) {
    guard let previous else { return }
    usleep(80_000)
    previous.activate()
}

/// Brings a window to the front: its app out of hiding and active, the window out of the Dock and on top of the
/// app's own. The app that was in front before eyes raised anything is kept in raised-from, for putBack().
func bringForward(_ win: Win) throws {
    if fm.fileExists(atPath: file("control-off")) { throw failure("control is off (`eyes control on` turns it back on)") }
    guard let app = NSRunningApplication(processIdentifier: pid_t(win.pid)) else { throw failure("\(win.app) isn't running") }
    let front = frontApp()?.processIdentifier
    let kept = ((try? String(contentsOfFile: file("raised-from"), encoding: .utf8)) ?? "").split(separator: " ").compactMap { pid_t($0) }
    // While a window eyes raised is still in front, the app from before it stays the one to go back to.
    let from = kept.count == 2 && kept[1] == front ? kept[0] : front
    if let from, from != app.processIdentifier { save("raised-from", Data("\(from) \(app.processIdentifier)".utf8)) }
    if app.isHidden { app.unhide() }
    if let node = axWindow(for: win) {
        AXUIElementSetAttributeValue(node, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(node, kAXRaiseAction as CFString)
    }
    app.activate()
    for _ in 0..<40 where frontApp()?.processIdentifier != app.processIdentifier { usleep(20_000) }
    guard frontApp()?.processIdentifier == app.processIdentifier else {
        throw failure("macOS kept \(win.app) from coming forward")
    }
    usleep(250_000)  // a window coming out of the Dock is still growing back
}

/// Puts the app that was in front before eyes raised a window back in front. Its name, or nil with nothing to put back.
func putBack() -> String? {
    let kept = ((try? String(contentsOfFile: file("raised-from"), encoding: .utf8)) ?? "").split(separator: " ").compactMap { pid_t($0) }
    try? fm.removeItem(atPath: file("raised-from"))
    guard let pid = kept.first, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
    app.activate()
    return app.localizedName
}

/// Set by --front: the person agreed that this key combo may bring the app forward for a moment.
var mayBorrowFront = false

/// Runs keys for the target app: straight to its process. Browsers ignore keys while in the background,
/// and bringing one forward takes focus from whatever the person clicked, so that happens only with --front.
func withKeys(_ body: () throws -> Void) throws {
    guard let pid = keyPid, browserNames.contains(where: { (keyApp ?? "").contains($0) }) else { try body(); return }
    guard mayBorrowFront else {
        throw failure("\(keyApp ?? "the browser") ignores keys while in the background. Use fill or type (they go in through Accessibility), or add --front to bring it forward for this key")
    }
    let previous = try borrowFront(pid)
    keyPid = nil  // the target is in front now: ordinary keys reach it
    defer { giveBack(previous); keyPid = pid }
    try body()
}

/// Scrolls a browser page by about dy points without keys, wheel or focus: the element that sits dy
/// past the visible edge is brought into view, which moves the page by that much.
func scrollPage(_ win: Win, by dy: Int) throws {
    guard let page = webArea(in: win), let view = axFrame(page) else { throw failure("no page in \(win.app)") }
    let visible = view.intersection(win.rect)
    let all = elements(in: win, includeText: true, limit: 4000, offscreen: true).filter { $0.frame.height > 0 && $0.frame.height < visible.height }
    let goal: Element?
    if dy > 0 {
        let edge = visible.maxY + CGFloat(dy)
        goal = all.filter { $0.frame.maxY > visible.maxY + 4 && $0.frame.maxY <= edge }.max { $0.frame.maxY < $1.frame.maxY }
            ?? all.filter { $0.frame.maxY > visible.maxY + 4 }.min { $0.frame.maxY < $1.frame.maxY }
    } else {
        let edge = visible.minY + CGFloat(dy)
        goal = all.filter { $0.frame.minY < visible.minY - 4 && $0.frame.minY >= edge }.min { $0.frame.minY < $1.frame.minY }
            ?? all.filter { $0.frame.minY < visible.minY - 4 }.max { $0.frame.minY < $1.frame.minY }
    }
    guard let goal else { throw failure(dy > 0 ? "already at the bottom" : "already at the top") }
    let result = AXUIElementPerformAction(goal.ref, "AXScrollToVisible" as CFString)
    if result != .success { throw failure("\(win.app) would not scroll (\(result.rawValue))") }
}

/// Where a browser window's page starts, in screen points; nil for other apps.
func pageTop(of win: Win) -> CGFloat? {
    guard browserNames.contains(where: { win.app.contains($0) }), let page = webArea(in: win), let frame = axFrame(page) else { return nil }
    return frame.minY
}

/// A browser window's page: the element that holds the web content.
func webArea(in win: Win) -> AXUIElement? {
    guard let root = axWindow(for: win) else { return nil }
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (node, depth) = stack.popLast(), visited < 1500 {
        visited += 1
        if axString(node, kAXRoleAttribute) == "AXWebArea" { return node }
        if depth < 12 { for child in axChildren(node) { stack.append((child, depth + 1)) } }
    }
    return nil
}

/// What a field holds now, read back from the app.
func fieldValue(_ node: AXUIElement) -> String { axString(node, kAXValueAttribute) }

/// Moves to an element and acts on it the most exact way it allows: pressed or focused through
/// Accessibility, else clicked at its centre. In ghost mode the person's pointer never moves.
func activate(_ target: Element, in win: Win) throws {
    // Accessibility finds the exact element; the click on it is real (the owner, 2026-11-21: "ghost mode should be
    // real clicks"). In ghost mode the pointer hops there and straight back; --soft posts it to the app instead.
    if ghostMode() { try ghostClick(at: target.center, button: .left, count: 1); return }
    try glide(to: target.center)
    try click(at: nil, button: .left, count: 1)
}

func act(_ name: String, _ detail: String, _ reach: Reach, at p: CGPoint?, _ body: () throws -> Void) {
    allow(reach, at: p, name)
    touch("actions.jsonl")  // the watcher reads pointer moves from now on as eyes', not the person's
    do {
        try body()
        logAction(name, detail)
    } catch is Takeover {
        logAction(name, detail + " (stopped: the person moved the mouse)")
        die("eyes: stopped: the person moved the mouse. Ask before going on.", 3)
    } catch {
        die("eyes: \(name) failed: \(error)")
    }
}

/// In ghost mode keys go to one app's process: the one named, else the window the person last worked in.
func aimKeys(_ app: String?) {
    guard ghostMode(), let win = targetWindow(app) else { return }
    keyPid = win.pid
    keyApp = win.app
}

func spot(_ p: CGPoint?) -> String { p.map { "at \(Int($0.x)),\(Int($0.y))" } ?? "where the pointer is" }

try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

switch command {
case "watch":
    await watch(fps: Double(option("--fps") ?? "") ?? 1)
case "snap":
    await snap()
case "summary":
    print((try? String(contentsOfFile: file("context.txt"), encoding: .utf8)) ?? "eyes: nothing captured yet", terminator: "")
case "read":
    let wins = windows()
    let lines = savedLines()
    if flag("--all") {
        for line in linesOf(nil, lines, wins) { print("\(line.x),\(line.y)  [\(windowAt(line.center, wins)?.app ?? "?")]  \(line.t)") }
    } else {
        let work = workWindow(wins)
        print("\(work?.app ?? "screen"): \(work?.title ?? "")")
        // Exact words from the app (fields with what they hold), plus pixel-read text only where the app gives none.
        let exact = work.map { elements(in: $0, includeText: true, limit: 2000) } ?? []
        if let place = work.flatMap(pagePlace(of:)) { print("(\(place))") }
        for line in linesOf(work, exactLines(exact, lines, pageTop: work.flatMap(pageTop(of:))), wins) { print("\(Int(line.center.x)),\(Int(line.center.y))  \(line.t)") }
    }
case "ax":
    let includeText = flag("--text")
    guard let win = targetWindow(option("--app")) else { die("eyes: no window to read", 1) }
    let found = elements(in: win, includeText: includeText)
    print("\(win.app): \(win.title)")
    if found.isEmpty { print("(nothing readable through Accessibility here; eyes read gives the text on screen)") }
    for item in found where item.role != "AXDialog" { print("\(Int(item.center.x)),\(Int(item.center.y))  \(item.kind)  \(item.display)") }
case "click-on", "press":
    softClicks = flag("--soft")
    let app = option("--app")
    let nth = max(1, Int(option("--nth") ?? "") ?? 1)
    let needle = args.joined(separator: " ")
    if needle.isEmpty { die("usage: eyes \(command) TEXT [--nth N] [--app NAME]", 2) }
    guard let win = targetWindow(app) else { die("eyes: no window", 1) }
    let found = matches(needle, in: win)
    if command == "press" {
        guard found.count >= nth, let node = pressable(found[nth - 1]) else {
            die("eyes: nothing pressable says \"\(needle)\" in \(win.app)", 1)
        }
        let target = found[nth - 1]
        act("press", "\"\(target.text.prefix(60))\" in \(win.app)", .pointer, at: target.center) {
            if ghostMode(), clickable(target.center) { ghostGlide(to: target.center) }
            let result = AXUIElementPerformAction(node, kAXPressAction as CFString)
            if result != .success {
                throw NSError(domain: "eyes", code: Int(result.rawValue),
                              userInfo: [NSLocalizedDescriptionKey: "\(win.app) refused the press (\(result.rawValue))"])
            }
        }
    } else {
        var wins = windows()  // only spots where the window is on top, inside the visible screen, and not covered
        var open = found.filter { windowAt($0.center, wins)?.pid == win.pid && clickable($0.center) && reachable($0, pid: win.pid) }
        // Under another window, or hidden or minimized: it comes forward for the click, and the app that was in
        // front goes back after it.
        var raised = false
        if open.count < nth, !readOnlyApps().contains(win.app),
           found.contains(where: { win.rect.contains($0.center) && clickable($0.center) && windowAt($0.center, wins)?.pid != win.pid }) {
            do { try bringForward(win) } catch { die("eyes: click-on failed: \(error.localizedDescription)", 1) }
            raised = true
            wins = windows()
            open = found.filter { windowAt($0.center, wins)?.pid == win.pid && clickable($0.center) && reachable($0, pid: win.pid) }
        }
        var spotFound: CGPoint? = open.count >= nth ? open[nth - 1].center : nil
        if spotFound == nil {  // not in the accessibility tree: the text read off the screen
            let seen = linesOf(nil, savedLines(), wins).filter { $0.t.localizedCaseInsensitiveContains(needle) }.map(\.center).filter(clickable)
            if seen.count >= nth { spotFound = seen[nth - 1] }
        }
        guard let p = spotFound else {
            if raised { _ = putBack() }
            die("eyes: \"\(needle)\" is not on screen", 1)
        }
        let element = open.count >= nth ? open[nth - 1] : nil
        act("click", "on \"\(needle.prefix(60))\" at \(Int(p.x)),\(Int(p.y))", .pointer, at: p) {
            if let element { try activate(element, in: win) }
            else if ghostMode() { try ghostClick(at: p, button: .left, count: 1) }
            else { try click(at: p, button: .left, count: 1) }
        }
        if raised { _ = putBack() }
    }
case "find":
    let app = option("--app")
    let needle = args.joined(separator: " ")
    if needle.isEmpty { die("usage: eyes find TEXT [--app NAME]", 2) }
    if let win = targetWindow(app) {
        let found = matches(needle, in: win)
        if !found.isEmpty {
            for item in found.prefix(8) {
                let note = !clickable(item.center) ? "  (off screen or under the Dock: scroll to it first)"
                    : !reachable(item, pid: win.pid) ? "  (covered by something in front: scroll to it first)" : ""
                print("\(Int(item.center.x)),\(Int(item.center.y))  \(item.text.prefix(120))  [\(item.kind), \(win.app)]\(note)")
            }
            exit(0)
        }
    }
    let wins = windows()
    let found = linesOf(nil, savedLines(), wins).filter { $0.t.localizedCaseInsensitiveContains(needle) }
    if found.isEmpty { die("eyes: \"\(needle)\" is not on screen", 1) }
    for line in found { print("\(Int(line.center.x)),\(Int(line.center.y))  \(line.t)  [\(windowAt(line.center, wins)?.app ?? "?")]") }
case "wait":
    let pattern = option("--until")
    let app = option("--app")
    let timeout = Double(option("--timeout") ?? "") ?? 60
    waitFor(pattern: pattern, change: flag("--change"), app: app, timeout: timeout)
case "trust":
    let prompt = flag("--prompt")
    let accessibility = prompt ? AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) : AXIsProcessTrusted()
    let recording = CGPreflightScreenCaptureAccess()
    if prompt, !recording { _ = CGRequestScreenCaptureAccess() }
    print("screen recording: \(recording ? "allowed" : "not allowed") · mouse and keyboard: \(accessibility ? "allowed" : "not allowed")")
case "front":
    print(String(decoding: encode(workWindow(windows())?.json ?? [:]), as: UTF8.self))
case "windows":
    // Every window front to back: where it is and how much of it shows; then hidden apps and minimized windows.
    let wins = windows()
    for (i, w) in wins.enumerated() {
        let (share, over) = shown(w, wins)
        let shows = share > 0.97 ? "all of it shows"
            : "\(Int(share * 100))% shows, " + (over.isEmpty ? "the rest is off screen" : "under \(over.joined(separator: ", "))")
        let title = privateApps.contains(w.app) ? "" : ": \"\(w.title.prefix(60))\""
        print("\(i + 1). \(w.app)\(title) at \(Int(w.rect.minX)),\(Int(w.rect.minY)) \(Int(w.rect.width))×\(Int(w.rect.height)) · \(shows)")
    }
    for running in NSWorkspace.shared.runningApplications where running.activationPolicy == .regular {
        let name = running.localizedName ?? "?"
        if running.isHidden { print("hidden: \(name)"); continue }
        if privateApps.contains(name) { continue }
        let axApplication = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(axApplication, 0.3)
        for node in (axRaw(axApplication, kAXWindowsAttribute) as? [AXUIElement]) ?? [] where (axRaw(node, kAXMinimizedAttribute) as? Bool) == true {
            print("minimized: \(name): \"\(axString(node, kAXTitleAttribute).prefix(60))\"")
        }
    }
case "raise":
    // A window brought forward, out of hiding or the Dock; `eyes back` puts back the app that was in front.
    guard let app = args.first else { die("usage: eyes raise APP [TITLE]   (eyes windows lists them)", 2) }
    guard let win = windowNamed(app, title: args.dropFirst().joined(separator: " ")) else { die("eyes: no such \(app) window (eyes windows lists them)", 1) }
    if privateApps.contains(win.app) { die("eyes: raise refused: \(win.app) is never shown to eyes", 4) }
    do { try bringForward(win) } catch { die("eyes: raise failed: \(error.localizedDescription)", 1) }
    logAction("raise", "\(win.app) \"\(win.title.prefix(60))\"")
    print("in front: \(win.app): \"\(win.title.prefix(60))\" (eyes back puts back what was in front)")
case "back":
    if fm.fileExists(atPath: file("control-off")) { die("eyes: back refused: control is off (`eyes control on` turns it back on)", 4) }
    guard let name = putBack() else { die("eyes: nothing to put back: eyes raised no window", 1) }
    logAction("back", name)
    print("in front again: \(name)")
case "pos":
    let at = pointer()
    print("\(Int(at.x)),\(Int(at.y))")
case "move":
    let ms = Int(option("--ms") ?? "") ?? 0
    guard let p = point(args, 0) else { die("usage: eyes move X Y [--ms N]", 2) }
    act("move", spot(p), .pointer, at: p) {
        if ghostMode() {
            ghostGlide(to: p)
            if let win = windowAt(p, windows()) { ghostMouse(.mouseMoved, p, win) }  // hover effects
        } else { try glide(to: p, ms: ms) }
    }
case "click", "dblclick", "rclick":
    softClicks = flag("--soft")
    let p = point(args, 0)
    let right = command == "rclick"
    let ghost = ghostMode()
    act(command, spot(p), right ? .keys : .pointer, at: p ?? (ghost ? ghostSpot() : pointer())) {
        if ghost { try ghostClick(at: p ?? ghostSpot(), button: right ? .right : .left, count: command == "dblclick" ? 2 : 1) }
        else { try click(at: p, button: right ? .right : .left, count: command == "dblclick" ? 2 : 1) }
    }
case "drag":
    guard let a = point(args, 0), let b = point(args, 2) else { die("usage: eyes drag X1 Y1 X2 Y2", 2) }
    act("drag", "\(spot(a)) to \(Int(b.x)),\(Int(b.y))", .keys, at: a) {
        guard ghostMode() else { try drag(from: a, to: b); return }
        guard let win = windowAt(a, windows()) else { throw failure("no window at the drag's start") }
        ghostGlide(to: a)
        pause(80_000...150_000)
        setGhost(a, pressed: true)
        ghostMouse(.leftMouseDown, a, win)
        pause(120_000...200_000)
        let steps = max(10, Int(handTime(hypot(b.x - a.x, b.y - a.y)) / 16))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let e = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            let q = CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
            setGhost(q, pressed: true)
            ghostMouse(.leftMouseDragged, q, win)
            usleep(16_000)
        }
        pause(80_000...150_000)
        ghostMouse(.leftMouseUp, b, win)
        setGhost(b)
    }
case "scroll":
    let ms = Int(option("--ms") ?? "") ?? 0
    let dx = Int(option("--dx") ?? "") ?? 0
    let at = option("--at").flatMap { value -> CGPoint? in
        let parts = value.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }
    if let goal = option("--to") {  // exact: the app brings that element into view, no pointer or wheel
        let needle = goal.lowercased()
        guard let win = targetWindow(option("--app")),
              let found = elements(in: win, includeText: true, limit: 3000, offscreen: true).first(where: { $0.text.lowercased().contains(needle) })
        else { die("eyes: \"\(goal)\" is not in the window", 1) }
        act("scroll", "to \"\(goal.prefix(60))\"", .pointer, at: nil) {
            let result = AXUIElementPerformAction(found.ref, "AXScrollToVisible" as CFString)
            if result != .success { throw failure("\(win.app) would not scroll to it (\(result.rawValue))") }
        }
        exit(0)
    }
    guard let dy = args.first.flatMap({ Int($0) }) else { die("usage: eyes scroll DY [--dx DX] [--at X,Y] | --to TEXT [--app NAME]  (DY > 0 scrolls down)", 2) }
    let ghost = ghostMode()
    act("scroll", "\(dy > 0 ? "down" : "up") \(abs(dy)) \(spot(at))", .pointer, at: at ?? (ghost ? ghostSpot() : pointer())) {
        if ghost {
            let spotAt = at ?? ghostSpot()
            if let win = windowAt(spotAt, windows()), browserNames.contains(where: { win.app.contains($0) }) {
                // Browsers take no wheel events posted to them: the page scrolls by arrow keys instead,
                // from the page itself (out of any field), with the front borrowed for a moment.
                ghostGlide(to: spotAt)
                try scrollPage(win, by: dy)
                return
            }
            ghostScroll(dy: dy, dx: dx, at: spotAt)
            return
        }
        if let at { try glide(to: at) }
        try scroll(dy: dy, dx: dx, ms: ms)
    }
case "type":
    mayBorrowFront = flag("--front")
    aimKeys(option("--app"))
    let text = args.joined(separator: " ")
    if text.isEmpty { die("usage: eyes type TEXT [--app NAME]", 2) }
    act("type", "\(text.count) characters", .keys, at: nil) {
        guard ghostMode(), let pid = keyPid else { typeText(text); return }
        // At the caret of the app's focused field, through Accessibility: nothing comes forward.
        guard let node = axElement(AXUIElementCreateApplication(pid_t(pid)), kAXFocusedUIElementAttribute),
              inputRoles.contains(axString(node, kAXRoleAttribute)) else {
            throw failure("no text field has focus in \(keyApp ?? "the app"); fill LABEL TEXT finds one by its label")
        }
        if AXUIElementSetAttributeValue(node, kAXSelectedTextAttribute as CFString, text as CFString) != .success {
            try withKeys { typeText(text) }
        }
    }
case "key":
    mayBorrowFront = flag("--front")
    aimKeys(option("--app"))
    guard let combo = args.first else { die("usage: eyes key COMBO (cmd+l, escape, shift+tab …)", 2) }
    act("key", combo, .keys, at: nil) { try withKeys { key(combo) } }
case "open":
    // In the tab being used, never a new one: the address goes in through Accessibility, and Return is
    // the one key that needs the browser in front for a moment.
    let app = option("--app") ?? "Firefox"
    guard let url = args.first, url.contains(".") || url.contains("://") else { die("usage: eyes open URL [--app NAME]", 2) }
    guard let win = targetWindow(app) else { die("eyes: no \(app) window", 1) }
    let top = pageTop(of: win) ?? win.rect.minY + 120
    // The address bar by its own name: a page's search box or form field can sit above a misread page top,
    // and an address typed there goes into the page's form.
    // Only fields inside the window's own frame, between its top edge and the page: a page field scrolled out of
    // view keeps a frame above the window. Firefox names the bar by the address it shows on some pages, so the
    // name is a preference, not a requirement.
    let fields = elements(in: win, includeText: false).filter {
        ($0.role == "AXComboBox" || $0.role == "AXTextField") && $0.frame.minY >= win.rect.minY && $0.frame.maxY <= top
    }
    let named = fields.first(where: { $0.label.range(of: "enter address|address and search|address bar|smart search|location", options: [.regularExpression, .caseInsensitive]) != nil })
    guard let bar = named ?? fields.first(where: { $0.role == "AXComboBox" }) ?? (fields.count == 1 ? fields.first : nil) else {
        die("eyes: no address bar in \(win.app) (fields in the toolbar: \(fields.map(\.label).prefix(4)))", 1)
    }
    aimKeys(win.app)
    act("open", url, .keys, at: nil) {
        // The browser comes forward before the address goes in, and any failure puts back what the bar showed: a bar
        // holding an address that never loaded reads as a page that did, and the next action lands on the old page.
        let previous = try borrowFront(win.pid)
        let shown = axString(bar.ref, kAXValueAttribute)
        func undo(_ message: String) -> NSError {
            AXUIElementSetAttributeValue(bar.ref, kAXValueAttribute as CFString, shown as CFString)
            giveBack(previous)
            return failure(message)
        }
        guard AXUIElementSetAttributeValue(bar.ref, kAXValueAttribute as CFString, url as CFString) == .success else {
            throw undo("\(win.app) wouldn't take the address")
        }
        _ = focusField(bar.ref)
        // Return goes wherever the cursor is: anywhere but the address bar it presses a button or follows a link on
        // the page, so check first.
        var inBar = false
        for _ in 0..<4 {
            if let typing = focus(of: win), bar.frame.insetBy(dx: -2, dy: -2).contains(typing.center) { inBar = true; break }
            _ = focusField(bar.ref)
            usleep(60_000)
        }
        guard inBar else { throw undo("the address bar didn't take the cursor, so Return wasn't pressed") }
        keyPid = nil
        key("return")
        giveBack(previous)
    }
    print("opened \(url) in the current tab")
case "tab":
    // A browser's tabs only: the strip above the page, never a radio button on the page itself.
    let app = option("--app") ?? "Firefox"
    guard let win = targetWindow(app) else { die("eyes: no \(app) window", 1) }
    let top = pageTop(of: win) ?? win.rect.minY + 80
    let tabs = elements(in: win, includeText: false).filter { $0.role == "AXRadioButton" && $0.frame.maxY <= top }
    let closing = flag("--close")
    let wanted = args.joined(separator: " ").lowercased()
    if wanted.isEmpty {
        for t in tabs { print("\(t.value == "1" ? "*" : " ") \(t.label)") }
        exit(0)
    }
    guard let tab = tabs.first(where: { $0.label.lowercased() == wanted }) ?? tabs.first(where: { $0.label.lowercased().contains(wanted) }) else {
        die("eyes: no tab says \"\(wanted)\"; eyes tab lists them", 1)
    }
    if closing {  // the close button drawn on that tab (its sibling in the tree), so no other tab can be closed by mistake
        func buttonOnTab() -> AXUIElement? {
            elements(in: win, includeText: false)
                .first { $0.role == "AXButton" && $0.label.lowercased().hasPrefix("close tab") && tab.frame.insetBy(dx: -2, dy: -2).contains($0.center) }?.ref
        }
        // A narrow tab shows its close button only while selected: select it, close it, go back to the tab in use.
        let wasOn = tabs.first { $0.value == "1" }
        var closeButton = buttonOnTab()
        if closeButton == nil, let node = pressable(tab) {
            _ = AXUIElementPerformAction(node, kAXPressAction as CFString)
            usleep(250_000)
            closeButton = buttonOnTab()
        }
        defer { if let wasOn, wasOn.label != tab.label, let node = pressable(wasOn) { _ = AXUIElementPerformAction(node, kAXPressAction as CFString) } }
        guard let closeButton else { die("eyes: that tab has no close button", 1) }
        act("tab", "close \"\(tab.label.prefix(60))\"", .pointer, at: nil) {
            if AXUIElementPerformAction(closeButton, kAXPressAction as CFString) != .success { throw failure("\(win.app) would not close it") }
        }
        print("closed tab: \(tab.label)")
        exit(0)
    }
    act("tab", "\"\(tab.label.prefix(60))\"", .pointer, at: nil) {
        guard let node = pressable(tab), AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else {
            throw failure("\(win.app) would not switch to that tab")
        }
    }
    print("on tab: \(tab.label)")
case "grid":
    // The last full capture with a coordinate grid every 100 points: what's seen in it is where a click lands.
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: file("latest.jpg")) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { die("eyes: no capture yet (eyes look)", 1) }
    let points = CGDisplayBounds(CGMainDisplayID()).width
    saveJPEG(gridded(img, origin: .zero, scale: CGFloat(img.width) / points, step: 100), "look-grid.jpg", width: img.width)
    print(file("look-grid.jpg"))
case "zoom":
    // A close-up of one region at the screen's full detail, gridded in screen points every 50.
    guard args.count >= 4, let x = Double(args[0]), let y = Double(args[1]), let w = Double(args[2]), let h = Double(args[3]), w > 0, h > 0 else {
        die("usage: eyes zoom X Y W H   (a region in screen points, top-left X Y)", 2)
    }
    // macOS's own region capture, at the display's full detail (two pixels a point on a Retina screen).
    let raw = file("zoom-raw.png")
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = ["-x", "-R", "\(Int(x)),\(Int(y)),\(Int(w)),\(Int(h))", raw]
    do { try task.run() } catch { die("eyes: capture failed (\(error.localizedDescription))") }
    task.waitUntilExit()
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: raw) as CFURL, nil), let part = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        die("eyes: capture failed: allow Screen Recording for your terminal app", 1)
    }
    try? fm.removeItem(atPath: raw)
    let scale = CGFloat(part.width) / CGFloat(w)
    let step: CGFloat = max(w, h) > 600 ? 100 : 50
    saveJPEG(gridded(part, origin: CGPoint(x: x, y: y), scale: scale, step: step), "zoom.jpg", width: part.width)
    print("\(file("zoom.jpg"))  (\(Int(w))×\(Int(h)) points at \(Int(x)),\(Int(y)), grid every \(Int(step)))")
case "video":
    // A whole video from its address is read without playing it.
    if let url = args.first, url.contains("://") { study(url); exit(0) }
    // A stretch of one window with its sound, for videos whose point is spoken: a sheet of its frames, and what was said.
    let app = option("--app")
    let seconds = min(180, max(2, Double(args.first ?? "") ?? 15))
    if fm.fileExists(atPath: file("paused")) { die("eyes: video refused: eyes is paused (eyes resume)", 4) }
    guard var win = targetWindow(app) else { die("eyes: no \(app ?? "work") window to record", 1) }
    if privateApps.contains(win.app) || privateApps.contains(windows().first?.app ?? "") { die("eyes: video refused: a password manager is in view", 4) }
    for tool in ["ffmpeg", "whisper-cli"] where runTool(["which", tool]).status != 0 { die("eyes: video needs \(tool): brew install ffmpeg whisper-cpp", 1) }
    let model = file("models/ggml-small.bin")
    if !fm.fileExists(atPath: model) {
        die("eyes: video needs its speech model: curl -L --create-dirs -o \(model) https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin", 1)
    }
    // Hidden, minimized or all but covered, a window draws nothing to record: it comes forward for the recording,
    // and the app that was in front goes back after.
    let raised = win.id == 0 || shown(win, windows()).share < 0.05
    if raised {
        do { try bringForward(win) } catch { die("eyes: video failed: \(error.localizedDescription)", 1) }
        guard let onScreen = targetWindow(win.app), onScreen.id != 0 else {
            _ = putBack()
            die("eyes: \(win.app)'s window didn't come on screen", 1)
        }
        win = onScreen
    }
    let caf = file("video.caf"), wav = file("video.wav")
    func cleanUp() {
        restoreVolume()
        if raised { _ = putBack() }
        try? fm.removeItem(atPath: caf)
        try? fm.removeItem(atPath: wav)
    }
    restoreVolume()  // from a run that was killed
    try? fm.removeItem(atPath: file("video.jpg"))  // never last run's frames taken for this one's
    // Never left half-done: the speakers come back and the sound is deleted on a stop signal, or when anything hangs.
    let stops = [SIGINT, SIGTERM, SIGHUP].map { sig -> DispatchSourceSignal in
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        source.setEventHandler { cleanUp(); exit(130) }
        source.resume()
        return source
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 120) { cleanUp(); die("eyes: video gave up: the recording or the transcript hung", 1) }
    func take(muted: Bool) async -> Recorder {
        try? fm.removeItem(atPath: caf)
        quietSpeakers(mute: muted)
        do {
            let taken = try await record(win, seconds: seconds, every: max(1.5, seconds / 16), soundURL: URL(fileURLWithPath: caf))
            restoreVolume()
            return taken
        } catch {
            cleanUp()
            die("eyes: video failed: \(error.localizedDescription). It needs Screen & System Audio Recording for your terminal app")
        }
    }
    // The speakers stay silent while it records. Whether a muted Mac still records sound is learned on the first
    // silent take and kept in audio-when-muted; where it doesn't, the speakers go to 15% instead.
    let learned = try? String(contentsOfFile: file("audio-when-muted"), encoding: .utf8)
    var taken = await take(muted: learned != "silent")
    if learned == nil {
        if taken.peak > 0.001 { save("audio-when-muted", Data("heard".utf8)) }
        else {
            taken = await take(muted: false)  // silent while muted: once more at 15%, to learn whether muting was why
            if taken.peak > 0.001 { save("audio-when-muted", Data("silent".utf8)) }
        }
    }
    if raised { _ = putBack() }  // recorded: what was in front comes back before the transcript
    logAction("video", "\(Int(seconds)) s of \(win.app)")
    frameSheet(taken.frames)
    var heard = "(no sound: the player may be muted. Instagram's starts muted: press its sound button, then record again)"
    if taken.peak > 0.001 {
        let converted = runTool(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-i", caf, "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav])
        let said = converted.status == 0 ? runTool(["whisper-cli", "-m", model, "-l", "auto", "-np", "-f", wav]) : (status: converted.status, out: "")
        let lines = said.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        heard = said.status != 0 ? "(the transcript failed: exit \(said.status))" : lines.isEmpty ? "(sound, but no words)" : lines.joined(separator: "\n")
    }
    cleanUp()  // the sound is deleted; the frames and the transcript stay until eyes off
    save("video.txt", Data((heard + "\n").utf8))
    withExtendedLifetime(stops) {}
    print("video: \(Int(seconds)) s of \(win.app): \(win.title)")
    print(taken.frames.isEmpty ? "frames: none (nothing moved, or the window wasn't drawn)" : "frames: \(file("video.jpg")) (\(taken.frames.count), each marked with its time)")
    print("heard:\n\(heard)")
case "volume":
    // The Mac's output volume: shown, or set to what the task needs.
    func show() {
        let parts = (volumeSettings() ?? "?,?").split(separator: ",")
        print("volume: \(parts.first ?? "?")\(parts.last == "true" ? " (muted)" : "")")
    }
    guard let level = args.first else { show(); exit(0) }
    if fm.fileExists(atPath: file("control-off")) { die("eyes: volume refused: control is off (`eyes control on` turns it back on)", 4) }
    switch level {
    case "mute": setVolume(nil, muted: true)
    case "unmute": setVolume(nil, muted: false)
    default:
        guard let n = Int(level), (0...100).contains(n) else { die("usage: eyes volume [0-100|mute|unmute]", 2) }
        setVolume(n, muted: n == 0)
    }
    try? fm.removeItem(atPath: file("volume-before"))  // set now, so a killed video run's old level isn't put back over it
    logAction("volume", level)
    show()
case "mode":
    switch args.first {
    case "real":
        touch("mode-real")
        print("eyes: real mode: eyes drives your pointer and keyboard (it stops when you move the mouse)")
    case "ghost":
        try? fm.removeItem(atPath: file("mode-real"))
        print("eyes: ghost mode: eyes has its own AI cursor; your pointer and keyboard stay yours")
    case nil:
        print(ghostMode() ? "ghost: the AI cursor, your pointer untouched" : "real: eyes drives your pointer")
    default:
        die("usage: eyes mode [ghost|real]", 2)
    }
case "fill":
    let allowChrome = flag("--chrome")  // flags first, so none is read as part of the text
    let app = option("--app")
    let nth = max(1, Int(option("--nth") ?? "") ?? 1)
    // Every fill names where its words came from, checked, never from memory (the owner, 2026-11-21).
    guard let source = option("--source") else {
        die("eyes: fill needs --source: the file the text was checked against, a URL, or `user` for words the person gave", 2)
    }
    if source != "user", !source.contains("://") {
        let path = (source as NSString).expandingTildeInPath.components(separatedBy: ":").first ?? source
        if !fm.fileExists(atPath: path) { die("eyes: --source \(source) does not exist; check the fact in a real file first", 2) }
    }
    guard args.count >= 2 else { die("usage: eyes fill LABEL TEXT --source FILE|URL|user [--nth N] [--app NAME]", 2) }
    let label = args[0]
    let text = args.dropFirst().joined(separator: " ")
    guard let win = targetWindow(app) else { die("eyes: no window", 1) }
    let wanted = label.lowercased()
    var inputs = elements(in: win, includeText: false, limit: 3000, offscreen: true).filter { inputRoles.contains($0.role) }
    // In a browser, fields on the page only: the address bar is never a form field (--chrome to allow it).
    // In a browser, the page's own fields only (wherever they're scrolled), never the address bar: --chrome allows it.
    if !allowChrome, let page = webArea(in: win) { inputs = inputs.filter { descends($0.ref, from: page) } }
    let fields = inputs.filter { $0.label.lowercased() == wanted } + inputs.filter { $0.label.lowercased() != wanted && $0.label.lowercased().contains(wanted) }
    guard fields.count >= nth else { die("eyes: no field labelled \"\(label)\" in \(win.app) (eyes read lists the fields)", 1) }
    let field = fields[nth - 1]
    aimKeys(win.app)
    act("fill", "\"\(field.label.prefix(50))\" with \(text.count) characters, source \(source)", .keys, at: nil) {
        if !clickable(field.center) || !win.rect.contains(field.center) {  // out of view: the app brings it in
            _ = AXUIElementPerformAction(field.ref, "AXScrollToVisible" as CFString)
            usleep(250_000)
        }
        let center = axFrame(field.ref).map { CGPoint(x: $0.midX, y: $0.midY) } ?? field.center
        if ghostMode() { ghostGlide(to: center) }
        else { NSRunningApplication(processIdentifier: pid_t(win.pid))?.activate(); try glide(to: center) }
        // Ghost mode leaves focus where the person put it: a value can be set without it.
        if !ghostMode() {
            guard focusField(field.ref) else { throw failure("\(win.app) would not focus that field") }
            usleep(120_000)
        }
        // A rich editor on a page (it shows as a text field, not a text area) drops the line breaks of a value set
        // through Accessibility, so multi-line text is pasted there, with the browser in front for that moment.
        // Such editors make every line a paragraph, so blank lines between paragraphs are folded away.
        let richEditor = text.contains("\n") && field.role == "AXTextField" && browserNames.contains(where: { win.app.contains($0) })
        if richEditor {
            _ = focusField(field.ref)
            let previous = try borrowFront(win.pid)
            keyPid = nil
            pasteText(text.replacingOccurrences(of: "\n\n", with: "\n"))
            giveBack(previous)
        } else if AXUIElementSetAttributeValue(field.ref, kAXValueAttribute as CFString, text as CFString) != .success {
            guard !ghostMode() else { throw failure("\(win.app) won't take the text through Accessibility; `eyes mode real` types it instead") }
            pasteText(text)
        }
        usleep(150_000)
        let held = fieldValue(field.ref)
        let probe = String(text.prefix(24).split(separator: "\n").first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard held.contains(probe) else {
            throw failure("the field holds \"\(held.prefix(60))\" after filling; nothing else was touched")
        }
        print("filled: \(field.label.prefix(60)) = \"\(held.prefix(80))\"")
    }
default:
    die("eyes: unknown command \(command)", 2)
}
