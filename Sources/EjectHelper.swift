// Eject Helper — see what's holding a drive, then eject it.
//
// Built as a plain swiftc app bundle (see build.sh). No Xcode project needed.

import SwiftUI
import AppKit
import ApplicationServices
import Darwin

// MARK: - Shell

struct ShellResult {
    let status: Int32
    let out: String
    let err: String
    var combined: String { (out + err).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs a tool and reads both pipes concurrently so a big stdout can't deadlock on stderr.
@discardableResult
func shell(_ path: String, _ args: [String]) -> ShellResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    // Never inherit a cwd on the volume we're about to inspect — we'd show up as a blocker.
    p.currentDirectoryURL = URL(fileURLWithPath: "/")

    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe

    do { try p.run() } catch {
        return ShellResult(status: -1, out: "", err: "Could not run \(path): \(error.localizedDescription)")
    }

    var outData = Data(), errData = Data()
    let group = DispatchGroup()
    let q = DispatchQueue.global(qos: .userInitiated)
    group.enter(); q.async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter(); q.async { errData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.wait()
    p.waitUntilExit()

    return ShellResult(status: p.terminationStatus,
                       out: String(decoding: outData, as: UTF8.self),
                       err: String(decoding: errData, as: UTF8.self))
}

/// Runs a shell command as root via an authorization prompt (the standard macOS password sheet).
func shellAsAdmin(_ command: String, prompt: String) -> ShellResult {
    let escaped = command
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    let promptEscaped = prompt
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    let script = "do shell script \"\(escaped)\" with prompt \"\(promptEscaped)\" with administrator privileges"
    var r = shell("/usr/bin/osascript", ["-e", script])
    // `do shell script` hands text back with CR line endings in some cases.
    r = ShellResult(status: r.status,
                    out: r.out.replacingOccurrences(of: "\r", with: "\n"),
                    err: r.err.replacingOccurrences(of: "\r", with: "\n"))
    return r
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// MARK: - Volumes

struct VolumeItem: Identifiable, Hashable {
    var id: String { mountPath }
    let mountPath: String
    let name: String
    let device: String          // e.g. /dev/disk7s1
    let isEjectable: Bool
    let isRemovable: Bool
    let isInternal: Bool
    let total: Int64
    let free: Int64

    var url: URL { URL(fileURLWithPath: mountPath) }
    var isExternal: Bool { isEjectable || isRemovable || !isInternal }
}

func bsdDevice(forMountPath path: String) -> String {
    var s = statfs()
    guard statfs(path, &s) == 0 else { return "—" }
    return withUnsafeBytes(of: &s.f_mntfromname) { raw in
        String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
    }
}

func listVolumes() -> [VolumeItem] {
    let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsBrowsableKey
    ]
    let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                    options: [.skipHiddenVolumes]) ?? []
    var out: [VolumeItem] = []
    for u in urls {
        guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
        if v.volumeIsBrowsable == false { continue }
        let path = u.path
        out.append(VolumeItem(
            mountPath: path,
            name: v.volumeName ?? u.lastPathComponent,
            device: bsdDevice(forMountPath: path),
            isEjectable: v.volumeIsEjectable ?? false,
            isRemovable: v.volumeIsRemovable ?? false,
            isInternal: v.volumeIsInternal ?? true,
            total: Int64(v.volumeTotalCapacity ?? 0),
            free: Int64(v.volumeAvailableCapacity ?? 0)
        ))
    }
    return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

// MARK: - Blockers

enum Health: String {
    case ok            = "Responding"
    case notResponding = "Not responding"
    case stuckIO       = "Stuck waiting on disk"
    case stopped       = "Suspended"
    case zombie        = "Zombie"
    case unknown       = "—"

    var color: Color {
        switch self {
        case .ok: return .green
        case .notResponding, .stuckIO: return .red
        case .stopped, .zombie: return .orange
        case .unknown: return .secondary
        }
    }

    var isTrouble: Bool {
        self == .notResponding || self == .stuckIO || self == .stopped || self == .zombie
    }

    var hint: String {
        switch self {
        case .stuckIO:
            return "This process is blocked inside a disk read/write. It usually can't be quit normally — Force Quit is the way out."
        case .notResponding:
            return "The app isn't servicing events (spinning beachball). Quit may be ignored; Force Quit will work."
        case .stopped:
            return "The process is suspended and won't respond until it's resumed. Force Quit ends it."
        case .zombie:
            return "The process has exited but hasn't been reaped by its parent."
        case .ok:
            return "The process is alive and responding."
        case .unknown:
            return ""
        }
    }
}

struct OpenFileRef: Identifiable, Hashable {
    let id = UUID()
    let fd: String
    let path: String
    var isCWD: Bool { fd == "cwd" }
    var isRoot: Bool { fd == "rtd" }
}

struct Blocker: Identifiable, Hashable {
    let pid: Int32
    var command: String
    var user: String
    var files: [OpenFileRef]
    var isDissenter: Bool = false
    var health: Health = .unknown
    var cpu: String = ""
    var appName: String? = nil
    var bundleURL: URL? = nil

    var id: Int32 { pid }
    var displayName: String { appName ?? command }
    var isCurrentUser: Bool { user == NSUserName() }

    var icon: NSImage {
        if let b = bundleURL { return NSWorkspace.shared.icon(forFile: b.path) }
        return NSWorkspace.shared.icon(for: .unixExecutable)
    }

    /// Only cwd/root entries — the process isn't reading anything, it's just parked there.
    var isOnlyParked: Bool { !files.isEmpty && files.allSatisfy { $0.isCWD || $0.isRoot } }
}

/// Parses `lsof -F` field output into per-process records.
func parseLsof(_ text: String) -> [Blocker] {
    var result: [Int32: Blocker] = [:]
    var pid: Int32 = -1
    var command = "", user = ""
    var fd = ""

    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let line = String(rawLine)
        guard let tag = line.first else { continue }
        let value = String(line.dropFirst())
        switch tag {
        case "p":
            pid = Int32(value) ?? -1
            command = ""; user = ""; fd = ""
        case "c": command = value
        case "L": user = value
        case "f": fd = value
        case "n":
            guard pid > 0 else { continue }
            if result[pid] == nil {
                result[pid] = Blocker(pid: pid, command: command, user: user, files: [])
            }
            if result[pid]?.command.isEmpty ?? false { result[pid]?.command = command }
            if result[pid]?.user.isEmpty ?? false { result[pid]?.user = user }
            let ref = OpenFileRef(fd: fd, path: value)
            if !(result[pid]?.files.contains(where: { $0.fd == ref.fd && $0.path == ref.path }) ?? false) {
                result[pid]?.files.append(ref)
            }
        default:
            continue
        }
    }
    return Array(result.values)
}

// MARK: - Health probes

/// Process state straight from the kernel: U = uninterruptible I/O wait, T = stopped, Z = zombie.
func processStates(pids: [Int32]) -> [Int32: (state: String, cpu: String)] {
    guard !pids.isEmpty else { return [:] }
    let r = shell("/bin/ps", ["-o", "pid=,state=,%cpu=", "-p", pids.map(String.init).joined(separator: ",")])
    var out: [Int32: (String, String)] = [:]
    for line in r.out.split(separator: "\n") {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, let pid = Int32(parts[0]) else { continue }
        out[pid] = (parts[1], parts[2])
    }
    return out
}

/// Beachball detection: ask the app's main thread a trivial Accessibility question with a short
/// timeout. A responsive app answers instantly; a hung one can't answer at all.
/// Needs Accessibility permission; without it we silently fall back to the kernel state.
func axIsResponding(pid: Int32) -> Bool? {
    guard AXIsProcessTrusted() else { return nil }
    guard NSRunningApplication(processIdentifier: pid) != nil else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.4)
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &value)
    switch err {
    case .cannotComplete, .notImplemented:
        return false                       // no answer in 0.4s — main thread is wedged
    case .apiDisabled, .invalidUIElement:
        return nil
    default:
        return true
    }
}

func health(pid: Int32, state: String?) -> Health {
    if let s = state {
        if s.contains("Z") { return .zombie }
        if s.contains("U") { return .stuckIO }
        if s.contains("T") { return .stopped }
    } else {
        return .unknown                    // ps didn't find it — already gone
    }
    if let responding = axIsResponding(pid: pid) {
        return responding ? .ok : .notResponding
    }
    return .ok
}

// MARK: - Actions

/// diskutil reports the blocker itself: "dissented by PID 53358 (/usr/bin/tail)"
func parseDissenter(_ text: String) -> Int32? {
    guard let range = text.range(of: #"dissented by PID (\d+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
    let digits = text[range].filter(\.isNumber)
    return Int32(digits)
}

/// Asks a process to quit (or kills it). Escalates to an admin prompt for other users' processes.
func performQuit(pid: Int32, name: String, force: Bool, mine: Bool) -> (ok: Bool, message: String) {
    var ok = false
    var message = ""

    if let app = NSRunningApplication(processIdentifier: pid) {
        ok = force ? app.forceTerminate() : app.terminate()
        if !ok { message = "\(name) refused the request." }
    }
    if !ok {
        let sig = force ? SIGKILL : SIGTERM
        if kill(pid, sig) == 0 {
            ok = true
            message = ""
        } else if errno == ESRCH {
            ok = true                       // already gone
            message = ""
        } else if errno == EPERM && !mine {
            let r = shellAsAdmin("/bin/kill -\(force ? 9 : 15) \(pid)",
                                 prompt: "Eject Helper needs administrator access to quit \(name).")
            ok = (r.status == 0)
            message = ok ? "" : (r.combined.contains("-128") ? "cancelled" : r.combined)
        } else {
            message = String(cString: strerror(errno))
        }
    }
    return (ok, message)
}

// MARK: - Model

@MainActor
final class Model: ObservableObject {
    @Published var volumes: [VolumeItem] = []
    @Published var selectedID: String?
    @Published var blockers: [Blocker] = []
    @Published var scanning = false
    @Published var busy = false
    @Published var status: String = ""
    @Published var statusIsError = false
    @Published var showAllVolumes = false
    @Published var lastScanIncludedSystem = false
    @Published var axTrusted = AXIsProcessTrusted()

    private var healthTimer: Timer?

    var selected: VolumeItem? { volumes.first { $0.id == selectedID } }

    var visibleVolumes: [VolumeItem] {
        showAllVolumes ? volumes : volumes.filter { $0.isExternal }
    }

    init() {
        refreshVolumes(selectFirst: true)
        let nc = NSWorkspace.shared.notificationCenter
        for note in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            nc.addObserver(forName: note, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshVolumes(selectFirst: false) }
            }
        }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshHealth() }
        }
    }

    func refreshVolumes(selectFirst: Bool) {
        let previous = selectedID
        volumes = listVolumes()
        if let previous, volumes.contains(where: { $0.id == previous }) {
            selectedID = previous
        } else {
            selectedID = visibleVolumes.first?.id
            blockers = []
            if previous != nil { setStatus("\(URL(fileURLWithPath: previous!).lastPathComponent) is no longer mounted.", error: false) }
        }
        _ = selectFirst
    }

    func setStatus(_ text: String, error: Bool) {
        status = text
        statusIsError = error
    }

    // MARK: Scanning

    func scan(includeSystem: Bool = false) {
        guard let vol = selected else { return }
        scanning = true
        lastScanIncludedSystem = includeSystem
        let path = vol.mountPath
        let dissenter = dissenterPID

        Task.detached(priority: .userInitiated) {
            let cmd = "/usr/sbin/lsof -nP -w -F pcLfn \(shellQuote(path))"
            let raw: String
            if includeSystem {
                let r = shellAsAdmin(cmd + " || true",
                                     prompt: "Eject Helper needs administrator access to see files opened by system processes.")
                if r.status != 0 && r.out.isEmpty {
                    await MainActor.run {
                        self.scanning = false
                        self.setStatus(r.combined.contains("-128") ? "Administrator scan cancelled."
                                                                  : "Administrator scan failed: \(r.combined)", error: true)
                    }
                    return
                }
                raw = r.out
            } else {
                raw = shell("/usr/sbin/lsof", ["-nP", "-w", "-F", "pcLfn", path]).out
            }

            var found = parseLsof(raw).filter { $0.pid != getpid() && $0.command != "lsof" }
            let states = processStates(pids: found.map(\.pid))

            for i in found.indices {
                let pid = found[i].pid
                let st = states[pid]
                found[i].cpu = st?.cpu ?? ""
                found[i].health = health(pid: pid, state: st?.state)
                found[i].isDissenter = (pid == dissenter)
                if let app = NSRunningApplication(processIdentifier: pid) {
                    found[i].appName = app.localizedName
                    found[i].bundleURL = app.bundleURL
                }
            }
            found.sort { a, b in
                if a.isDissenter != b.isDissenter { return a.isDissenter }
                if a.health.isTrouble != b.health.isTrouble { return a.health.isTrouble }
                let af = a.files.filter { !$0.isCWD && !$0.isRoot }.count
                let bf = b.files.filter { !$0.isCWD && !$0.isRoot }.count
                if af != bf { return af > bf }
                return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
            }

            let scanned = found
            await MainActor.run {
                self.blockers = scanned
                self.scanning = false
                self.axTrusted = AXIsProcessTrusted()
                if scanned.isEmpty {
                    self.setStatus(includeSystem
                        ? "Nothing is holding files open on this volume."
                        : "No programs of yours are using this volume. If it still won't eject, scan including system processes.",
                        error: false)
                }
            }
        }
    }

    /// Cheap refresh of just the health badges, so a frozen app that recovers updates itself.
    func refreshHealth() {
        guard !blockers.isEmpty, !scanning, !busy else { return }
        let pids = blockers.map(\.pid)
        Task.detached(priority: .utility) {
            let states = processStates(pids: pids)
            var updates: [Int32: (Health, String)] = [:]
            for pid in pids {
                let st = states[pid]
                updates[pid] = (health(pid: pid, state: st?.state), st?.cpu ?? "")
            }
            let latest = updates
            await MainActor.run {
                for i in self.blockers.indices {
                    if let u = latest[self.blockers[i].pid] {
                        self.blockers[i].health = u.0
                        self.blockers[i].cpu = u.1
                    }
                }
                // Drop rows for processes that have exited.
                self.blockers.removeAll { states[$0.pid] == nil }
            }
        }
    }

    // MARK: Ejecting

    private(set) var dissenterPID: Int32?

    func eject(force: Bool) {
        guard let vol = selected else { return }
        busy = true
        let path = vol.mountPath
        let name = vol.name
        let device = vol.device

        Task.detached(priority: .userInitiated) {
            var result: ShellResult
            if force {
                let unmount = shell("/usr/sbin/diskutil", ["unmount", "force", path])
                if unmount.status != 0 {
                    result = unmount
                } else {
                    // The mount point is gone now, so eject by device node — ejecting by path
                    // here fails with "Failed to find disk" and leaves the drive powered on.
                    var ejected = shell("/usr/sbin/diskutil", ["eject", device])
                    if ejected.status != 0 {
                        ejected = shell("/usr/sbin/diskutil", ["eject", path])
                    }
                    result = ejected.status == 0
                        ? ejected
                        : ShellResult(status: 0,
                                      out: "\(name) was force-unmounted and is safe to unplug, but the drive couldn't be powered down: \(ejected.combined)",
                                      err: "")
                }
            } else {
                result = shell("/usr/sbin/diskutil", ["eject", path])
            }

            let text = result.combined
            let pid = parseDissenter(text)
            let succeeded = (result.status == 0)

            await MainActor.run {
                self.busy = false
                self.dissenterPID = pid
                if succeeded {
                    self.blockers = []
                    self.setStatus("\(name) ejected — safe to unplug.", error: false)
                    self.refreshVolumes(selectFirst: false)
                } else {
                    self.setStatus(text.isEmpty ? "\(name) could not be ejected." : text, error: true)
                    self.scan(includeSystem: self.lastScanIncludedSystem)
                }
            }
        }
    }

    // MARK: Process actions

    func quit(_ b: Blocker, force: Bool) {
        busy = true
        let pid = b.pid
        let name = b.displayName
        let mine = b.isCurrentUser

        Task.detached(priority: .userInitiated) {
            let (ok, message) = performQuit(pid: pid, name: name, force: force, mine: mine)

            // Give it a moment to actually die before we re-check.
            try? await Task.sleep(nanoseconds: force ? 400_000_000 : 900_000_000)

            await MainActor.run {
                self.busy = false
                let stillAlive = kill(pid, 0) == 0
                if ok && !stillAlive {
                    self.setStatus("\(name) quit.", error: false)
                    self.blockers.removeAll { $0.pid == pid }
                } else if ok && stillAlive {
                    self.setStatus(force
                        ? "\(name) is taking a moment to die — it may be stuck in a disk operation."
                        : "\(name) was asked to quit but is still running. Try Force Quit.", error: true)
                    self.refreshHealth()
                } else {
                    self.setStatus("Couldn't quit \(name)\(message.isEmpty ? "" : ": \(message)")", error: true)
                }
            }
        }
    }

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// MARK: - Views

func fmtBytes(_ n: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f.string(fromByteCount: n)
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var confirmForceEject = false
    @State private var confirmForceQuit: Blocker?

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 220, idealWidth: 250, maxWidth: 340)
            detail
                .frame(minWidth: 520)
        }
        .frame(minWidth: 820, minHeight: 520)
        .onAppear { if model.selected != nil { model.scan() } }
        .onChange(of: model.selectedID) { _, _ in
            model.blockers = []
            model.status = ""
            if model.selected != nil { model.scan() }
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedID) {
                Section("Volumes") {
                    ForEach(model.visibleVolumes) { v in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: v.mountPath))
                                .resizable().frame(width: 26, height: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(v.name).lineLimit(1)
                                Text(v.total > 0 ? "\(fmtBytes(v.free)) free of \(fmtBytes(v.total))" : v.device)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(v.id)
                    }
                }
            }
            Divider()
            HStack {
                Toggle("Show internal volumes", isOn: $model.showAllVolumes)
                    .toggleStyle(.checkbox).font(.caption)
                Spacer()
                Button {
                    model.refreshVolumes(selectFirst: false)
                } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh the volume list")
            }
            .padding(8)
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let vol = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                header(vol)
                Divider()
                if !model.status.isEmpty { statusBar }
                blockerList
                Divider()
                footer
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "externaldrive").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("No external volumes mounted").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ vol: VolumeItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: vol.mountPath))
                .resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(vol.name).font(.title2.weight(.semibold))
                Text("\(vol.device) · \(vol.mountPath)")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            HStack(spacing: 8) {
                Button("Rescan") { model.scan(includeSystem: model.lastScanIncludedSystem) }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.scanning || model.busy)
                Button("Force Eject") { confirmForceEject = true }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.busy)
                Button("Eject") { model.eject(force: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy)
            }
        }
        .padding(14)
        .confirmationDialog("Force eject “\(vol.name)”?", isPresented: $confirmForceEject) {
            Button("Force Eject", role: .destructive) { model.eject(force: true) }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This unmounts the drive even though programs are still using it. Anything they hadn't finished writing will be lost, and those programs may show errors.")
        }
    }

    private var statusBar: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: model.statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.statusIsError ? .orange : .green)
            Text(model.status).font(.callout).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(model.statusIsError ? Color.orange.opacity(0.10) : Color.green.opacity(0.10))
    }

    private var blockerList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.blockers.isEmpty ? "Programs using this volume"
                                            : "Programs using this volume (\(model.blockers.count))")
                    .font(.headline)
                if model.scanning { ProgressView().controlSize(.small).padding(.leading, 4) }
                Spacer()
                if model.lastScanIncludedSystem {
                    Label("including system processes", systemImage: "lock.open")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 6)

            if model.blockers.isEmpty && !model.scanning {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.blockers) { b in
                            BlockerRow(blocker: b,
                                       onQuit: { model.quit(b, force: false) },
                                       onForceQuit: { confirmForceQuit = b },
                                       onReveal: { model.reveal($0) })
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("Force quit “\(confirmForceQuit?.displayName ?? "")”?",
                            isPresented: Binding(get: { confirmForceQuit != nil },
                                                 set: { if !$0 { confirmForceQuit = nil } })) {
            Button("Force Quit", role: .destructive) {
                if let b = confirmForceQuit { model.quit(b, force: true) }
                confirmForceQuit = nil
            }
            Button("Cancel", role: .cancel) { confirmForceQuit = nil }
        } message: {
            Text("The program is killed immediately. Unsaved work in it is lost.")
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No open files found on this volume.")
                .foregroundStyle(.secondary)
            if !model.lastScanIncludedSystem {
                Text("Background system processes — Spotlight indexing (mds), Time Machine (backupd), antivirus — run as root and are invisible without administrator access.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Scan Including System Processes…") { model.scan(includeSystem: true) }
            }
        }
        .padding(.horizontal, 14).padding(.top, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if !model.lastScanIncludedSystem && !model.blockers.isEmpty {
                Button("Include System Processes…") { model.scan(includeSystem: true) }
                    .controlSize(.small)
            }
            if !model.axTrusted {
                Button("Enable beachball detection…") { model.requestAccessibility() }
                    .controlSize(.small)
                    .help("Grant Accessibility access so Eject Helper can tell a hung app from a busy one.")
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

struct BlockerRow: View {
    let blocker: Blocker
    let onQuit: () -> Void
    let onForceQuit: () -> Void
    let onReveal: (String) -> Void

    @State private var expanded = false

    private var realFiles: [OpenFileRef] { blocker.files.filter { !$0.isCWD && !$0.isRoot } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: blocker.icon).resizable().frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(blocker.displayName).fontWeight(.semibold)
                        Text("PID \(blocker.pid)").font(.caption).foregroundStyle(.secondary)
                        if blocker.isDissenter {
                            Text("BLOCKING EJECT")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.red.opacity(0.15))
                                .foregroundStyle(.red)
                                .clipShape(Capsule())
                        }
                    }
                    HStack(spacing: 6) {
                        Circle().fill(blocker.health.color).frame(width: 7, height: 7)
                        Text(blocker.health.rawValue).font(.caption).foregroundStyle(blocker.health.color)
                        Text("·").foregroundStyle(.secondary).font(.caption)
                        Text(blocker.user).font(.caption).foregroundStyle(.secondary)
                        if !blocker.cpu.isEmpty {
                            Text("· \(blocker.cpu)% CPU").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if blocker.health.isTrouble {
                        Text(blocker.health.hint).font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 6) {
                    Button("Quit", action: onQuit)
                        .help("Ask the program to quit normally")
                    Button("Force Quit", action: onForceQuit)
                        .help("Kill the program immediately (unsaved work is lost)")
                }
                .controlSize(.small)
            }

            if !realFiles.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(realFiles) { f in
                            HStack(spacing: 6) {
                                Text(f.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                    .textSelection(.enabled)
                                Button {
                                    onReveal(f.path)
                                } label: { Image(systemName: "arrow.right.circle") }
                                    .buttonStyle(.borderless).controlSize(.small)
                                    .help("Reveal in Finder")
                                Spacer()
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("\(realFiles.count) open file\(realFiles.count == 1 ? "" : "s")")
                        .font(.caption)
                }
                .padding(.leading, 42)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var summary: String {
        if blocker.isOnlyParked {
            return "Not reading any files — its working folder is on this volume (a Terminal window or Finder window sitting there does this)."
        }
        if let first = realFiles.first {
            let extra = realFiles.count - 1
            return extra > 0 ? "\(first.path) + \(extra) more" : first.path
        }
        return "Holding this volume open."
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

@main
struct EjectHelperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("Eject Helper", id: "main") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) { } }
    }
}
