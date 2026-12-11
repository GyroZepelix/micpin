// micpin: keep your chosen microphone as the macOS default input, at a fixed volume.
// Single file, no dependencies. Build: swiftc -O micpin.swift -o micpin

import CoreAudio
import Darwin
import Foundation

let version = "0.1.0"
let agentLabel = "io.github.gyrozepelix.micpin"
let home = FileManager.default.homeDirectoryForCurrentUser.path
let configPath = ProcessInfo.processInfo.environment["MICPIN_CONFIG"] ?? "\(home)/.config/micpin/config.toml"
let logPath = "\(home)/Library/Logs/micpin.log"
let plistPath = "\(home)/Library/LaunchAgents/\(agentLabel).plist"
let uid = getuid()

func tilde(_ path: String) -> String {
    path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("micpin: \(message)\n".data(using: .utf8)!)
    exit(1)
}

// MARK: - Config

struct Config {
    var input: [String] = ["builtin"]
    var lockVolume = true
    var volume = 100
    var log = true
}

let defaultConfigText = """
# micpin configuration. After editing, run: micpin restart

# Input devices in priority order. The first one that is connected becomes
# the default input. "builtin" means the Mac's own microphone.
# Run `micpin status` to see the exact names of your devices.
input = ["builtin"]

# Put the pinned input back to this volume (0-100) when something changes it.
# With lock_volume = false, changes are only logged.
lock_volume = true
volume = 100

# Write events to ~/Library/Logs/micpin.log (see: micpin log).
log = true

"""

func stripComment(_ line: String) -> String {
    var inQuotes = false
    var out = ""
    for ch in line {
        if ch == "\"" { inQuotes.toggle() }
        if ch == "#" && !inQuotes { break }
        out.append(ch)
    }
    return out
}

func parseStrings(_ value: String) -> [String]? {
    var v = value
    if v.hasPrefix("[") && v.hasSuffix("]") { v = String(v.dropFirst().dropLast()) }
    var items: [String] = []
    var current: String? = nil
    for ch in v {
        if ch == "\"" {
            if let c = current { items.append(c); current = nil } else { current = "" }
        } else if current != nil {
            current!.append(ch)
        } else if ch != "," && !ch.isWhitespace {
            return nil
        }
    }
    return current == nil && !items.isEmpty ? items : nil
}

func loadConfig() -> (Config, [String]) {
    var config = Config()
    var problems: [String] = []
    guard let text = try? String(contentsOfFile: configPath, encoding: .utf8) else { return (config, problems) }
    for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
        let line = stripComment(raw).trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let bad = { problems.append("config line \(index + 1) ignored: \(line)") }
        guard parts.count == 2 else { bad(); continue }
        let (key, value) = (parts[0], parts[1])
        switch key {
        case "input":
            if let list = parseStrings(value) { config.input = list } else { bad() }
        case "lock_volume", "log":
            guard value == "true" || value == "false" else { bad(); continue }
            if key == "log" { config.log = value == "true" } else { config.lockVolume = value == "true" }
        case "volume":
            if let n = Int(value), (0...100).contains(n) { config.volume = n } else { bad() }
        default:
            problems.append("config line \(index + 1): unknown key \"\(key)\"")
        }
    }
    return (config, problems)
}

// MARK: - Logging

var logEnabled = true
let stdoutIsTTY = isatty(STDOUT_FILENO) != 0
let timeFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    let line = "\(timeFormat.string(from: Date())) \(message)\n"
    if stdoutIsTTY { print(line, terminator: ""); fflush(stdout) }
    guard logEnabled, let data = line.data(using: .utf8) else { return }
    if !FileManager.default.fileExists(atPath: logPath) {
        FileManager.default.createFile(atPath: logPath, contents: nil)
    }
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    }
}

func rotateLog() {
    let size = (try? FileManager.default.attributesOfItem(atPath: logPath)[.size] as? Int) ?? 0
    if size > 512 * 1024 {
        try? FileManager.default.removeItem(atPath: logPath + ".1")
        try? FileManager.default.moveItem(atPath: logPath, toPath: logPath + ".1")
    }
}

// MARK: - CoreAudio

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

func getIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var addr = address(selector, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func getU32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
    var addr = address(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
    return value
}

func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var value: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
    return v.takeRetainedValue() as String
}

struct Device {
    let id: AudioObjectID
    let name: String
    let uid: String
    let builtin: Bool
}

func inputDevices() -> [Device] {
    getIDs(systemObject, kAudioHardwarePropertyDevices).compactMap { id in
        guard !getIDs(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty else { return nil }
        return Device(id: id,
                      name: getString(id, kAudioObjectPropertyName) ?? "Device \(id)",
                      uid: getString(id, kAudioDevicePropertyDeviceUID) ?? "",
                      builtin: getU32(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn)
    }
}

func matches(_ device: Device, _ entry: String) -> Bool {
    let e = entry.lowercased()
    return (e == "builtin" && device.builtin) || device.name.lowercased() == e || device.uid.lowercased() == e
}

func preferred(_ devices: [Device], _ config: Config) -> Device? {
    for entry in config.input {
        if let d = devices.first(where: { matches($0, entry) }) { return d }
    }
    return nil
}

func defaultInput() -> AudioObjectID { getU32(systemObject, kAudioHardwarePropertyDefaultInputDevice) }

func setDefaultInput(_ id: AudioObjectID) -> Bool {
    var addr = address(kAudioHardwarePropertyDefaultInputDevice)
    var value = id
    return AudioObjectSetPropertyData(systemObject, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value) == noErr
}

func volumeAddress(_ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
    address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeInput, element)
}

/// Volume controls of a device: the main element if it has one, else per-channel elements.
func volumeElements(_ id: AudioObjectID) -> [AudioObjectPropertyElement] {
    var main = volumeAddress(kAudioObjectPropertyElementMain)
    if AudioObjectHasProperty(id, &main) { return [kAudioObjectPropertyElementMain] }
    return (1...8).filter { element in
        var addr = volumeAddress(element)
        return AudioObjectHasProperty(id, &addr)
    }
}

func getVolume(_ id: AudioObjectID) -> Float? {
    guard let element = volumeElements(id).first else { return nil }
    var addr = volumeAddress(element)
    var value: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
}

func setVolume(_ id: AudioObjectID, _ volume: Float) -> Bool {
    var ok = true
    for element in volumeElements(id) {
        var addr = volumeAddress(element)
        var value = Float32(volume)
        ok = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr && ok
    }
    return ok
}

func percent(_ volume: Float?) -> String {
    guard let v = volume else { return "-" }
    return "\(Int((v * 100).rounded()))%"
}

func appName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "pid \(pid)" }
    let path = String(cString: buffer)
    let parts = path.split(separator: "/")
    if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
    if let ext = parts.first(where: { $0.hasSuffix(".appex") }) {
        let name = String(ext.dropLast(6))
        return path.hasPrefix("/System/Library/ExtensionKit/") ? "System Settings (\(name))" : name
    }
    return parts.last.map(String.init) ?? "pid \(pid)"
}

/// Apps that are recording from any microphone right now.
func appsUsingMic() -> [String] {
    var names: [String] = []
    for process in getIDs(systemObject, kAudioHardwarePropertyProcessObjectList)
    where getU32(process, kAudioProcessPropertyIsRunningInput) != 0 {
        let name = appName(pid_t(bitPattern: getU32(process, kAudioProcessPropertyPID)))
        if !names.contains(name) { names.append(name) }
    }
    return names
}

// MARK: - Daemon

final class Daemon {
    let config: Config
    let queue = DispatchQueue(label: "micpin")
    var pinned: Device?
    var lastVolume: Float?
    var volumeListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    var volumeCheckPending = false
    var signalSources: [DispatchSourceSignal] = []

    init(config: Config) { self.config = config }

    func listen(_ object: AudioObjectID, _ addr: AudioObjectPropertyAddress,
                _ action: @escaping () -> Void) -> AudioObjectPropertyListenerBlock? {
        var a = addr
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        return AudioObjectAddPropertyListenerBlock(object, &a, queue, block) == noErr ? block : nil
    }

    func run() -> Never {
        let lock = config.lockVolume ? "volume locked at \(config.volume)%" : "volume not locked (logging only)"
        log("started: input = \(config.input), \(lock)")
        _ = listen(systemObject, address(kAudioHardwarePropertyDefaultInputDevice)) { [unowned self] in enforce() }
        _ = listen(systemObject, address(kAudioHardwarePropertyDevices)) { [unowned self] in enforce() }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { log("stopped"); exit(0) }
            source.resume()
            signalSources.append(source)
        }
        queue.async { [unowned self] in enforce() }
        dispatchMain()
    }

    /// Make the highest-priority connected device the default input.
    func enforce() {
        guard let target = preferred(inputDevices(), config) else { watch(nil); return }
        let current = defaultInput()
        if current != target.id {
            let from = current == kAudioObjectUnknown ? "none" : (getString(current, kAudioObjectPropertyName) ?? "Device \(current)")
            if setDefaultInput(target.id) {
                log("input: \(from) -> \(target.name)")
            } else {
                log("error: could not set input to \(target.name)")
            }
        }
        watch(target)
    }

    /// Follow volume changes of the pinned device.
    func watch(_ device: Device?) {
        if device?.id == pinned?.id { return }
        for (id, addr, block) in volumeListeners {
            var a = addr
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
        }
        volumeListeners = []
        pinned = device
        lastVolume = nil
        guard let device = device else { return }
        for element in volumeElements(device.id) {
            let addr = volumeAddress(element)
            if let block = listen(device.id, addr, { [unowned self] in scheduleVolumeCheck() }) {
                volumeListeners.append((device.id, addr, block))
            }
        }
        checkVolume()
    }

    /// Coalesce bursts (for example dragging a slider) into one check.
    func scheduleVolumeCheck() {
        if volumeCheckPending { return }
        volumeCheckPending = true
        queue.asyncAfter(deadline: .now() + 0.3) { [unowned self] in
            volumeCheckPending = false
            checkVolume()
        }
    }

    func checkVolume() {
        guard let device = pinned, let volume = getVolume(device.id) else { return }
        let apps = appsUsingMic()
        let who = apps.isEmpty ? "no app recording" : "recording: " + apps.joined(separator: ", ")
        if config.lockVolume {
            let target = Float(config.volume) / 100
            if abs(volume - target) > 0.005 {
                let ok = setVolume(device.id, target)
                log("volume: \(device.name) \(percent(volume)) -> \(ok ? percent(target) : "error, could not restore") (\(who))")
            }
        } else if let last = lastVolume, abs(volume - last) > 0.005 {
            log("volume: \(device.name) \(percent(last)) -> \(percent(volume)) (\(who))")
        }
        lastVolume = volume
    }
}

// MARK: - Agent management

@discardableResult
func shell(_ path: String, _ args: [String], quiet: Bool = true) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    if quiet { process.standardOutput = pipe; process.standardError = pipe }
    do { try process.run() } catch { return (-1, "") }
    let data = quiet ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func launchctl(_ args: String...) -> (status: Int32, output: String) { shell("/bin/launchctl", args) }

func agentState() -> String {
    let (status, output) = launchctl("print", "gui/\(uid)/\(agentLabel)")
    if status == 0 {
        if let line = output.split(separator: "\n").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ") }) {
            return "running (\(line.trimmingCharacters(in: .whitespaces)))"
        }
        return "loaded, not running (see: micpin log)"
    }
    return FileManager.default.fileExists(atPath: plistPath) ? "stopped (start with: micpin start)" : "not installed (run: micpin install)"
}

func startAgent() {
    guard FileManager.default.fileExists(atPath: plistPath) else { fail("not installed, run: micpin install") }
    _ = launchctl("bootout", "gui/\(uid)/\(agentLabel)")
    let (status, output) = launchctl("bootstrap", "gui/\(uid)", plistPath)
    if status != 0 { fail("launchctl bootstrap failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))") }
}

func install() {
    guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { fail("cannot find own path") }
    let fm = FileManager.default
    if !fm.fileExists(atPath: configPath) {
        try? fm.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard fm.createFile(atPath: configPath, contents: defaultConfigText.data(using: .utf8)) else { fail("cannot write \(configPath)") }
        print("Created config: \(tilde(configPath))")
    }
    let plist: [String: Any] = [
        "Label": agentLabel,
        "ProgramArguments": [exe, "run"],
        "RunAtLoad": true,
        "KeepAlive": true,
        "ProcessType": "Interactive",
        "StandardOutPath": "/dev/null",
        "StandardErrorPath": logPath,
    ]
    try? fm.createDirectory(atPath: (plistPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
          fm.createFile(atPath: plistPath, contents: data) else { fail("cannot write \(plistPath)") }
    startAgent()
    print("Installed login agent: \(tilde(plistPath))")
    print("micpin is \(agentState()). Check with: micpin status")
}

func uninstall() {
    _ = launchctl("bootout", "gui/\(uid)/\(agentLabel)")
    try? FileManager.default.removeItem(atPath: plistPath)
    print("Removed login agent. Kept config (\(tilde(configPath))) and log (\(tilde(logPath))).")
}

// MARK: - Commands

func status() {
    let (config, problems) = loadConfig()
    let devices = inputDevices()
    let pin = preferred(devices, config)
    let current = defaultInput()
    print("micpin \(version): \(agentState())")
    print("Config: \(tilde(configPath))\(FileManager.default.fileExists(atPath: configPath) ? "" : " (missing, using defaults)")")
    print("  input = \(config.input), lock_volume = \(config.lockVolume), volume = \(config.volume), log = \(config.log)")
    for p in problems { print("  warning: \(p)") }
    print("\nInput devices (* = current default input):")
    let width = max(10, devices.map(\.name.count).max() ?? 0)
    for d in devices {
        var tags: [String] = []
        if d.builtin { tags.append("builtin") }
        if d.id == pin?.id { tags.append("pinned") }
        let mark = d.id == current ? "*" : " "
        let name = d.name.padding(toLength: width, withPad: " ", startingAt: 0)
        let vol = percent(getVolume(d.id)).padding(toLength: 5, withPad: " ", startingAt: 0)
        print("  \(mark) \(name)  \(vol)  \(tags.joined(separator: ", "))")
    }
    if pin == nil { print("  (none of the configured inputs is connected)") }
    let apps = appsUsingMic()
    print("\nRecording from a mic now: \(apps.isEmpty ? "nothing" : apps.joined(separator: ", "))")
}

let usage = """
micpin \(version): keep your chosen microphone as the default input, at a fixed volume.

Usage: micpin <command>

  status      Show input devices, volumes, config, and whether micpin is running
  log [-f]    Show the event log (-f: keep following it)
  start       Start the background agent
  stop        Stop it until you run start or log in again
  restart     Restart it, for example after editing the config
  install     Create the config if missing and register the login agent
  uninstall   Remove the login agent (keeps config and log)
  run         Run in the foreground (this is what the agent runs)
  version     Print the version

Config: \(tilde(configPath))
Log:    \(tilde(logPath))
"""

let args = Array(CommandLine.arguments.dropFirst())
switch args.first ?? "help" {
case "run":
    let (config, problems) = loadConfig()
    logEnabled = config.log
    rotateLog()
    problems.forEach { log("warning: \($0)") }
    Daemon(config: config).run()
case "status":
    status()
case "log":
    guard FileManager.default.fileExists(atPath: logPath) else { print("No log yet: \(tilde(logPath))"); exit(0) }
    let follow = args.contains("-f")
    shell("/usr/bin/tail", ["-n", "50"] + (follow ? ["-f"] : []) + [logPath], quiet: false)
case "start":
    startAgent()
    print("micpin is \(agentState())")
case "stop":
    _ = launchctl("bootout", "gui/\(uid)/\(agentLabel)")
    print("micpin stopped. It starts again at next login, or with: micpin start")
case "restart":
    startAgent()
    print("micpin is \(agentState())")
case "install":
    install()
case "uninstall":
    uninstall()
case "version", "--version", "-v":
    print(version)
case "help", "--help", "-h":
    print(usage)
default:
    print(usage)
    exit(2)
}
