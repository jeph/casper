import AppKit
import ApplicationServices
import CoreAudio
import CoreGraphics
import Darwin
import Foundation

func fail(_ message: String) -> Never {
  fputs("error: \(message)\n", stderr)
  exit(1)
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
  var val: AnyObject?
  return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
}

func findAll(_ el: AXUIElement, maxDepth: Int = 12, depth: Int = 0, match: (AXUIElement) -> Bool) -> [AXUIElement] {
  var results: [AXUIElement] = []
  if match(el) { results.append(el) }
  if depth < maxDepth, let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
    for child in children {
      results += findAll(child, maxDepth: maxDepth, depth: depth + 1, match: match)
    }
  }
  return results
}

func runningApp(_ bundleID: String) -> NSRunningApplication? {
  NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
}

func waitUntil(timeout: Double, interval: Double = 0.2, check: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(timeout)
  while Date() < deadline {
    if check() { return true }
    RunLoop.main.run(until: Date().addingTimeInterval(interval))
  }
  return check()
}

func dumpTree(_ el: AXUIElement, depth: Int = 0) {
  let indent = String(repeating: "  ", count: depth)
  let role = attr(el, kAXRoleAttribute) as? String ?? "?"
  let sub = attr(el, kAXSubroleAttribute) as? String ?? ""
  let title = attr(el, kAXTitleAttribute) as? String ?? ""
  let desc = attr(el, kAXDescriptionAttribute) as? String ?? ""
  let val = (attr(el, kAXValueAttribute) as? String).map { String($0.prefix(80)) } ?? ""
  let enabled = attr(el, kAXEnabledAttribute) as? Bool
  var parts = [role]
  if !sub.isEmpty { parts.append("(\(sub))") }
  if !title.isEmpty { parts.append("title=\(title.debugDescription)") }
  if !desc.isEmpty { parts.append("desc=\(desc.debugDescription)") }
  if !val.isEmpty { parts.append("val=\(val.debugDescription)") }
  if let enabled, !enabled { parts.append("DISABLED") }
  print("\(indent)\(parts.joined(separator: " "))")
  if depth < 10, let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
    for child in children { dumpTree(child, depth: depth + 1) }
  }
}

func findWindow(bundleID: String, title: String) -> AXUIElement? {
  guard let app = runningApp(bundleID) else { return nil }
  let axApp = AXUIElementCreateApplication(app.processIdentifier)
  return findAll(axApp, maxDepth: 2) {
    (attr($0, kAXRoleAttribute) as? String) == "AXWindow" && (attr($0, kAXTitleAttribute) as? String) == title
  }.first
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
  fail("usage: casper-ax <dump|wait-step|click-button|allow-dialog|set-default-input|dictate|read-text> ...")
}

switch cmd {
case "dump":
  guard args.count >= 2 else { fail("usage: dump <bundle_id>") }
  guard let app = runningApp(args[1]) else { fail("app not running: \(args[1])") }
  dumpTree(AXUIElementCreateApplication(app.processIdentifier))

case "wait-step":
  guard args.count >= 4 else { fail("usage: wait-step <bundle_id> <window_title> <step_desc> [timeout]") }
  let bundleID = args[1]
  let windowTitle = args[2]
  let stepDesc = args[3]
  let timeout = args.count >= 5 ? (Double(args[4]) ?? 20.0) : 20.0
  let ok = waitUntil(timeout: timeout) {
    guard let win = findWindow(bundleID: bundleID, title: windowTitle) else { return false }
    return !findAll(win) { (attr($0, kAXDescriptionAttribute) as? String) == stepDesc }.isEmpty
  }
  if !ok { fail("timed out waiting for \(stepDesc) in \(bundleID) window \(windowTitle)") }
  // Let SwiftUI's 0.35s page slide transition finish before interacting with the new step.
  Thread.sleep(forTimeInterval: 0.45)

case "click-button":
  guard args.count >= 4 else { fail("usage: click-button <bundle_id> <window_title> <desc_prefix> [timeout]") }
  let bundleID = args[1]
  let windowTitle = args[2]
  let prefix = args[3]
  let timeout = args.count >= 5 ? (Double(args[4]) ?? 20.0) : 20.0
  if let app = runningApp(bundleID) {
    app.activate()
  }
  var target: AXUIElement?
  let ok = waitUntil(timeout: timeout) {
    guard let win = findWindow(bundleID: bundleID, title: windowTitle) else { return false }
    target = findAll(win) {
      guard (attr($0, kAXRoleAttribute) as? String) == "AXButton" else { return false }
      let label = (attr($0, kAXDescriptionAttribute) as? String) ?? (attr($0, kAXTitleAttribute) as? String) ?? ""
      let enabled = (attr($0, kAXEnabledAttribute) as? Bool) ?? true
      return enabled && label.hasPrefix(prefix)
    }.first
    return target != nil
  }
  guard ok, let button = target else {
    fail("timed out waiting for enabled button '\(prefix)' in \(bundleID) window '\(windowTitle)'")
  }
  let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
  if status != .success { fail("AXPress failed for '\(prefix)': \(status.rawValue)") }

case "allow-dialog":
  guard args.count >= 2 else { fail("usage: allow-dialog <button_title> [timeout]") }
  let buttonTitle = args[1]
  let timeout = args.count >= 3 ? (Double(args[2]) ?? 15.0) : 15.0
  var target: AXUIElement?
  let ok = waitUntil(timeout: timeout) {
    for ra in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.UserNotificationCenter") {
      let ax = AXUIElementCreateApplication(ra.processIdentifier)
      target = findAll(ax) {
        guard (attr($0, kAXRoleAttribute) as? String) == "AXButton" else { return false }
        let label = (attr($0, kAXTitleAttribute) as? String) ?? (attr($0, kAXDescriptionAttribute) as? String) ?? ""
        return label == buttonTitle
      }.first
      if target != nil { return true }
    }
    return false
  }
  guard ok, let button = target else { fail("timed out waiting for dialog button '\(buttonTitle)'") }
  let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
  if status != .success { fail("AXPress failed on dialog button '\(buttonTitle)': \(status.rawValue)") }

case "set-default-input":
  guard args.count >= 2 else { fail("usage: set-default-input <device_uid>") }
  var uid: CFString = args[1] as CFString
  var devID: AudioObjectID = 0
  var size = UInt32(MemoryLayout<AudioObjectID>.size)
  var translateAddr = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )
  let s1 = withUnsafePointer(to: &uid) { ptr in
    AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &translateAddr,
      UInt32(MemoryLayout<CFString>.size),
      ptr,
      &size,
      &devID
    )
  }
  if s1 != noErr || devID == 0 { fail("audio device UID not found: \(args[1]) (status \(s1))") }
  var defAddr = AudioObjectPropertyAddress(
    mSelector: kAudioHardwarePropertyDefaultInputDevice,
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain
  )
  let s2 = AudioObjectSetPropertyData(
    AudioObjectID(kAudioObjectSystemObject),
    &defAddr,
    0,
    nil,
    UInt32(MemoryLayout<AudioObjectID>.size),
    &devID
  )
  if s2 != noErr { fail("failed to set default input device \(devID) (status \(s2))") }

case "dictate":
  guard args.count >= 4 else { fail("usage: dictate <editor_bundle_id> <shm_path> <total_frames>") }
  let editorID = args[1]
  let shmPath = args[2]
  guard let totalFrames = UInt64(args[3]), totalFrames > 0 else { fail("invalid total_frames: \(args[3])") }
  guard let editor = runningApp(editorID) else { fail("editor not running: \(editorID)") }

  let fd = open(shmPath, O_RDWR)
  if fd < 0 { fail("cannot open shm file \(shmPath)") }
  defer { close(fd) }
  guard let raw = mmap(nil, 64, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), raw != MAP_FAILED else {
    fail("mmap failed on \(shmPath)")
  }
  defer { munmap(raw, 64) }
  let header = raw.assumingMemoryBound(to: UInt64.self)

  editor.activate()
  Thread.sleep(forTimeInterval: 0.5)

  let src = CGEventSource(stateID: .hidSystemState)
  func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
    guard let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else {
      fail("failed to construct CGEvent")
    }
    ev.flags = flags
    ev.post(tap: .cghidEventTap)
  }

  // Hold Option+Space (Casper's default push-to-talk shortcut).
  postKey(58, down: true, flags: .maskAlternate)
  Thread.sleep(forTimeInterval: 0.05)
  postKey(49, down: true, flags: .maskAlternate)
  defer {
    postKey(49, down: false, flags: .maskAlternate)
    Thread.sleep(forTimeInterval: 0.05)
    postKey(58, down: false, flags: [])
  }

  // Give Casper's audio capture a moment to start recording before streaming speech.
  Thread.sleep(forTimeInterval: 0.5)

  // Publish total_frames so CasperTestMic streams the PCM buffer.
  header[2] = 0
  OSMemoryBarrier()
  header[1] = totalFrames
  header[0] &+= 1
  OSMemoryBarrier()

  let expectedSeconds = Double(totalFrames) / 48000.0
  let consumed = waitUntil(timeout: max(15.0, expectedSeconds + 10.0), interval: 0.05) {
    OSMemoryBarrier()
    return header[2] >= totalFrames
  }
  if !consumed {
    fail("virtual mic did not finish consuming \(totalFrames) frames (read_pos=\(header[2]))")
  }
  // Short trailing silence before releasing the dictation hotkey.
  Thread.sleep(forTimeInterval: 0.4)

case "read-text":
  guard args.count >= 2 else { fail("usage: read-text <bundle_id>") }
  guard let app = runningApp(args[1]) else { fail("app not running: \(args[1])") }
  let axApp = AXUIElementCreateApplication(app.processIdentifier)
  let area = findAll(axApp) { (attr($0, kAXRoleAttribute) as? String) == "AXTextArea" }.first
  print((area.flatMap { attr($0, kAXValueAttribute) as? String }) ?? "")

default:
  fail("unknown command: \(cmd)")
}
