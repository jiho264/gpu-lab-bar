import Cocoa

// GPU server menu bar widget.
// It keeps one ssh session per server running a read-only shell loop (nvidia-smi, CPU temperatures
// from sysfs, squeue) that reports every second while the menu is open, else every 5 s, and shows GPUs, CPU temperatures, 5-minute averages and jobs.
// Servers come from ~/.config/gpu-lab-bar/hosts, one "ssh-alias [hot-limit-°C]" per line.

/// A server lost for this long changes colour in the menu bar (shorter gaps are reconnects, e.g. after sleep).
let downAfter: TimeInterval = 15
/// A stream that has been silent this long is dropped and reconnected (the slow cycle is 5 s).
let stallLimit: TimeInterval = 20
let reconnectDelay: TimeInterval = 5
let averageWindow: TimeInterval = 300

/// Sent to each server on stdin of `bash -s`. Read-only; each cycle prints tagged, "|"-separated records and "END".
/// The same stdin then carries commands: "fast" (every 1 s, jobs every 2 s) and "slow" (5 s, jobs 10 s).
/// It exits when stdin closes, so nothing stays behind on the server after a disconnect.
let probe = #"""
export LC_ALL=C
gpus() {
  local out apps uuid pid user secs job h f
  out=$(timeout 15 nvidia-smi --query-gpu=uuid,index,temperature.gpu,utilization.gpu,power.draw,memory.used,memory.total --format=csv,noheader,nounits </dev/null) || exit 1
  sed 's/, /|/g; s/^/G|/' <<<"$out"
  apps=$(timeout 15 nvidia-smi --query-compute-apps=gpu_uuid,pid --format=csv,noheader,nounits </dev/null)
  while IFS=', ' read -r uuid pid; do
    [ -n "$pid" ] || continue
    read -r user secs < <(ps -o user:32=,etimes= -p "$pid")
    job=$(grep -o 'job_[0-9]*' "/proc/$pid/cgroup" 2>/dev/null | head -n1)
    job=${job#job_}
    [ -n "$job" ] || job=$(awk -v p="$pid" '$1 == p { print $2; exit }' <<<"$pids")
    echo "A|$uuid|$user|$secs|$job"
  done <<<"$apps"
  for h in /sys/class/hwmon/hwmon*; do
    case $(<"$h/name") in coretemp|k10temp|zenpower) ;; *) continue ;; esac
    for f in "$h"/temp*_input; do
      case $(cat "${f%_input}_label" 2>/dev/null) in Package*|Tctl) echo "C|$(<"$f")" ;; esac
    done
  done
}
live() {
  local every=5 jobs_every=10 next_jobs=0 jobs= pids= cmd rc
  while :; do
    if ((SECONDS >= next_jobs)); then
      next_jobs=$((SECONDS + jobs_every))
      if command -v squeue >/dev/null; then
        jobs=$(timeout 15 squeue -h -a -o 'J|%i|%u|%T|%M|%b|%j' </dev/null)
        # pid -> job id from Slurm itself, for servers whose cgroup names do not carry it
        pids=$(timeout 15 scontrol listpids </dev/null 2>/dev/null)
      fi
    fi
    gpus
    [ -z "$jobs" ] || printf '%s\n' "$jobs"
    echo END || exit 0
    [ "$1" = once ] && return
    IFS= read -r -t "$every" cmd; rc=$?
    if ((rc == 0)); then
      case $cmd in
        fast) every=1 jobs_every=2 next_jobs=0 ;;
        slow) every=5 jobs_every=10 ;;
      esac
    elif ((rc <= 128)); then
      return
    fi
  done
}
live "$1"; exit
"""#

struct GPU { var uuid = "", index = 0, temp = 0.0, util = 0.0, power = 0.0, memUsed = 0.0, memTotal = 0.0 }
struct Proc { var uuid: String, user: String, seconds: Int, job: String }
struct Job { var id: String, user: String, state: String, elapsed: String, gres: String, name: String }
struct Snapshot {
    var gpus: [GPU] = [], procs: [Proc] = [], jobs: [Job] = []
    var cpu: [Double] = []   // package temperature, one per socket
}

enum State { case unknown, idle, busy, bad }

struct Server {
    let name: String
    let limit: Double?
    var last: Snapshot?
    var lastOK = Date.distantPast
    var failed = false
    var failedSince: Date?
    var broken = false   // ssh got in, but the GPU query failed
    var history: [(at: Date, util: Double, power: Double)] = []

    var average: (util: Double, power: Double)? {
        guard !history.isEmpty else { return nil }
        let n = Double(history.count)
        return (history.map(\.util).reduce(0, +) / n, history.map(\.power).reduce(0, +) / n)
    }
    /// Same rule as gpu-ntfy-monitor: hot when every GPU is at or above the server's limit.
    var hot: Bool {
        guard !failed, let limit, let g = last?.gpus, !g.isEmpty else { return false }
        return g.allSatisfy { $0.temp >= limit }
    }

    /// Menu bar colour of the name. unknown = no ssh connection (or no answer yet), bad = hot or the GPU
    /// query fails, busy = a GPU process or load of 5 % or more.
    var state: State {
        if failedSince.map({ Date().timeIntervalSince($0) >= downAfter }) == true { return broken ? .bad : .unknown }
        if hot { return .bad }
        guard let s = last else { return .unknown }
        return !s.procs.isEmpty || s.gpus.contains { $0.util >= 5 } ? .busy : .idle
    }

    mutating func record(_ s: Snapshot?, broken: Bool = false) {
        let now = Date()
        history.removeAll { now.timeIntervalSince($0.at) > averageWindow }
        guard let s else { failed = true; failedSince = failedSince ?? now; self.broken = broken; return }
        failed = false; failedSince = nil; last = s; lastOK = now
        // One sample per 5 s, so that the faster cycle while the menu is open does not weigh more.
        if !s.gpus.isEmpty, history.last.map({ now.timeIntervalSince($0.at) >= 4.5 }) ?? true {
            history.append((now, s.gpus.map(\.util).reduce(0, +) / Double(s.gpus.count), s.gpus.map(\.power).reduce(0, +)))
        }
    }
}

let home = NSHomeDirectory()
let cacheDir = home + "/.cache/gpu-lab-bar"
let hostsFile = home + "/.config/gpu-lab-bar/hosts"

func loadServers() -> [Server] {
    let text = (try? String(contentsOfFile: hostsFile, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap { line in
        let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let name = f.first, !name.hasPrefix("#"), !name.hasPrefix("-") else { return nil }
        return Server(name: name, limit: f.count > 1 ? Double(f[1]) : nil)
    }
}

func parse(_ text: String) -> Snapshot? {
    var s = Snapshot(), complete = false
    for line in text.split(separator: "\n") {
        let f = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        switch f[0] {
        case "G" where f.count >= 8:
            s.gpus.append(GPU(uuid: f[1], index: Int(f[2]) ?? 0, temp: Double(f[3]) ?? 0, util: Double(f[4]) ?? 0,
                              power: Double(f[5]) ?? 0, memUsed: Double(f[6]) ?? 0, memTotal: Double(f[7]) ?? 0))
        case "A" where f.count >= 5:
            s.procs.append(Proc(uuid: f[1], user: f[2], seconds: Int(f[3]) ?? 0, job: f[4]))
        case "C" where f.count >= 2:
            if let m = Double(f[1]) { s.cpu.append(m / 1000) }
        case "J" where f.count >= 7:
            s.jobs.append(Job(id: f[1], user: f[2], state: f[3], elapsed: f[4], gres: f[5], name: f[6...].joined(separator: "|")))
        case "END": complete = true
        default: break
        }
    }
    return complete && !s.gpus.isEmpty ? s : nil
}

func ssh(_ host: String, _ command: [String]) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    // A connection of its own (no shared master), so that ending the process ends the session on the server.
    p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                   "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes",
                   host] + command
    p.standardError = FileHandle.nullDevice
    return p
}

/// One reading, for the CLI test modes. Blocking. nil = unreachable or incomplete answer.
func fetch(_ host: String) -> Snapshot? {
    let p = ssh(host, ["bash", "-s", "once"])
    let input = Pipe(), output = Pipe()
    p.standardInput = input
    p.standardOutput = output
    do { try p.run() } catch { return nil }
    let kill = DispatchWorkItem { p.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: kill)
    try? input.fileHandleForWriting.write(contentsOf: Data(probe.utf8))
    try? input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    kill.cancel()
    return parse(String(decoding: data, as: UTF8.self))
}

/// The long-running session with one server. Used from the main thread only; reconnects by itself.
final class Feed {
    let host: String
    private let onReading: (Snapshot?, Bool) -> Void   // nil = lost; true = the server answered but the query failed
    private var process: Process?
    private var input: FileHandle?
    private var buffer = ""
    private var lastHeard = Date()
    private var fast = false

    init(_ host: String, onReading: @escaping (Snapshot?, Bool) -> Void) {
        self.host = host; self.onReading = onReading
    }

    func start() {
        let p = ssh(host, ["bash", "-s"])
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        buffer = ""; lastHeard = Date()
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { if self?.process === p { self?.receive(data) } }
        }
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.lost(p) } }
        process = p
        input = inPipe.fileHandleForWriting
        do { try p.run() } catch { process = nil; input = nil; onReading(nil, false); retry(); return }
        send(probe + "\n")   // the newline lets bash run the last line without waiting for more
        if fast { send("fast\n") }
    }

    func setFast(_ on: Bool) {
        fast = on
        send(on ? "fast\n" : "slow\n")
    }

    func checkStall() {
        if let p = process, p.isRunning, Date().timeIntervalSince(lastHeard) > stallLimit { p.terminate() }
    }

    private func send(_ s: String) { try? input?.write(contentsOf: Data(s.utf8)) }

    private func receive(_ data: Data) {
        buffer += String(decoding: data, as: UTF8.self)
        while let end = buffer.range(of: "END\n") {
            let frame = String(buffer[..<end.upperBound])
            buffer.removeSubrange(..<end.upperBound)
            lastHeard = Date()
            if let s = parse(frame) { onReading(s, false) }
        }
    }

    private func lost(_ p: Process) {
        guard process === p else { return }
        process = nil; input = nil
        // ssh itself exits with 255; another non-zero code comes from the script on the server.
        let remoteError = p.terminationReason == .exit
            && p.terminationStatus != 0 && p.terminationStatus != 255
        onReading(nil, remoteError)
        retry()
    }

    private func retry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + reconnectDelay) { [weak self] in
            if self?.process == nil { self?.start() }
        }
    }
}

// MARK: - Open in Terminal

/// Opens a Terminal window running `ssh user@host`, with the user that ~/.ssh/config gives for the host.
/// A .command file needs no Automation permission, unlike scripting Terminal.
func openTerminal(_ host: String) {
    // The name ends up in a shell script, so only the characters of a host name or alias are accepted.
    let safe = { (s: String) in !s.isEmpty && !s.hasPrefix("-") && s.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) } }
    guard safe(host) else { return }
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    p.arguments = ["-G", host]   // prints the effective config without connecting
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try? p.run()
    let config = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let user = config.split(separator: "\n").first { $0.hasPrefix("user ") }.map { String($0.dropFirst(5)) }
    let target = user.flatMap { safe($0) ? "\($0)@\(host)" : nil } ?? host
    let file = cacheDir + "/ssh-\(host).command"
    let script = "#!/bin/zsh\nclear\necho 'ssh \(target)'\nexec /usr/bin/ssh \(target)\n"
    guard (try? script.write(toFile: file, atomically: true, encoding: .utf8)) != nil else { return }
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file)
    NSWorkspace.shared.open(URL(fileURLWithPath: file))
}

// MARK: - Formatting

func duration(_ seconds: Int) -> String {
    let m = seconds / 60
    return m >= 1440 ? "\(m / 1440)d \(m % 1440 / 60)h" : m >= 60 ? "\(m / 60)h \(String(format: "%02d", m % 60))m" : "\(m)m"
}

/// GPUs in a squeue gres string such as "gres/gpu:4" or "gres/gpu:rtx:2".
func gpuCount(_ gres: String) -> String {
    guard gres.contains("gpu") else { return "" }
    return (gres.split(separator: ":").last.flatMap { Int($0.prefix(while: \.isNumber)) }).map { "\($0) GPU" } ?? ""
}

func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n - 1)) + "…" : s }

func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { .monospacedSystemFont(ofSize: size, weight: weight) }

// MARK: - Menu content

final class PanelView: NSView {
    static let width: CGFloat = 450
    var servers: [Server] = []
    private var buttons: [(rect: NSRect, host: String)] = []   // "Terminal" buttons, placed by layout
    private var pressed: String?
    override var isFlipped: Bool { true }

    private func button(at event: NSEvent) -> String? {
        let point = convert(event.locationInWindow, from: nil)
        return buttons.first { $0.rect.contains(point) }?.host
    }
    override func mouseDown(with event: NSEvent) { pressed = button(at: event); needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        let host = button(at: event)
        defer { pressed = nil; needsDisplay = true }
        guard let host, host == pressed else { return }
        enclosingMenuItem?.menu?.cancelTracking()   // close the menu
        openTerminal(host)
    }

    func update(_ s: [Server]) {
        servers = s
        setFrameSize(NSSize(width: Self.width, height: layout(draw: false)))
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) { _ = layout(draw: true) }

    /// One pass for both measuring and drawing, so the two cannot disagree. Returns the height.
    private func layout(draw: Bool) -> CGFloat {
        var y: CGFloat = 6
        buttons = []
        let x: CGFloat = 14, right = Self.width - 14
        func text(_ s: String, _ atX: CGFloat, _ color: NSColor = .labelColor, _ font: NSFont = mono(10), rightAligned: Bool = false) {
            guard draw else { return }
            let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
            a.draw(at: NSPoint(x: rightAligned ? atX - a.size().width : atX, y: y))
        }
        func separator() {
            y += 4
            if draw { NSColor.separatorColor.setFill(); NSRect(x: x, y: y, width: right - x, height: 1).fill() }
            y += 6
        }

        if servers.isEmpty {
            text("No servers: list them in ~/.config/gpu-lab-bar/hosts", x); return 30
        }
        for (i, sv) in servers.enumerated() {
            if i > 0 { separator() }
            let dim: NSColor = .secondaryLabelColor
            let dot: NSColor = sv.failed ? .systemOrange : sv.hot ? .systemRed : sv.last == nil ? .tertiaryLabelColor : .systemGreen
            text("●", x, dot, mono(10))
            text(sv.name, x + 14, .labelColor, mono(12, .bold))
            let button = NSRect(x: x + 68, y: y - 1, width: 70, height: 16)
            buttons.append((button, sv.name))
            if draw {
                NSColor.labelColor.withAlphaComponent(pressed == sv.name ? 0.25 : 0.1).setFill()
                NSBezierPath(roundedRect: button, xRadius: 4, yRadius: 4).fill()
            }
            y += 1
            text("Terminal ↗", button.minX + 5, .labelColor, mono(10))
            y -= 1
            if let cpu = sv.last?.cpu, !cpu.isEmpty {
                text("CPU " + cpu.map { "\(Int($0.rounded()))°C" }.joined(separator: " "), x + 148,
                     sv.failed ? .tertiaryLabelColor : .labelColor, mono(10, .semibold))
            }
            if let a = sv.average {
                text("5m avg  load \(Int(a.util.rounded()))%  ·  \(Int(a.power.rounded())) W", right, .labelColor, mono(10, .semibold), rightAligned: true)
            }
            y += 17
            guard let s = sv.last else {
                text(sv.failed ? "unreachable" : "loading…", x + 14, sv.failed ? .systemOrange : dim); y += 14
                continue
            }
            if sv.failed {
                let f = DateFormatter(); f.dateFormat = "HH:mm"
                text("unreachable, values from \(f.string(from: sv.lastOK))", x + 14, .systemOrange); y += 14
            }
            let ink: NSColor = sv.failed ? .tertiaryLabelColor : .labelColor

            for g in s.gpus {
                let hot = sv.limit.map { g.temp >= $0 } ?? false
                text("GPU\(g.index)", x + 14, dim)
                text("\(Int(g.temp))°C", x + 82, hot ? .systemRed : ink, mono(10, .semibold), rightAligned: true)
                if draw {
                    let bar = NSRect(x: x + 90, y: y + 3, width: 60, height: 7)
                    NSColor.labelColor.withAlphaComponent(0.15).setFill()
                    NSBezierPath(roundedRect: bar, xRadius: 3, yRadius: 3).fill()
                    if g.util > 0 {
                        var f = bar; f.size.width = max(bar.width * min(g.util, 100) / 100, 6)
                        (sv.failed ? NSColor.tertiaryLabelColor : .systemBlue).setFill()
                        NSBezierPath(roundedRect: f, xRadius: 3, yRadius: 3).fill()
                    }
                }
                text("\(Int(g.util))%", x + 184, ink, rightAligned: true)
                text("\(Int(g.power.rounded()))W", x + 224, ink, rightAligned: true)
                text(String(format: "%.0f/%.0fG", g.memUsed / 1024, g.memTotal / 1024), x + 284, dim, rightAligned: true)
                let procs = s.procs.filter { $0.uuid == g.uuid }
                if let p = procs.max(by: { $0.seconds < $1.seconds }) {
                    let owner = p.job.isEmpty ? "no job" : "#\(p.job)"
                    let more = Set(procs.map(\.user)).count > 1 ? "+" : ""
                    text(clip("\(p.user)\(more) \(owner)", 21), x + 294, ink)
                } else {
                    text("idle", x + 294, .tertiaryLabelColor)
                }
                y += 14
            }

            // Jobs: running ones one per line; processes outside Slurm too; waiting ones only counted.
            let running = s.jobs.filter { $0.state != "PENDING" }
            var outside: [String: Int] = [:]
            for p in s.procs where p.job.isEmpty { outside[p.user] = max(outside[p.user] ?? 0, p.seconds) }
            if !running.isEmpty || !outside.isEmpty { y += 3 }
            for j in running {
                text("▶ #\(j.id)", x + 14, ink, mono(10, .semibold))
                text(clip(j.user, 10), x + 82, ink)
                text(j.elapsed, x + 208, ink, mono(10, .semibold), rightAligned: true)
                text(gpuCount(j.gres), x + 220, dim)
                text(clip(j.state == "RUNNING" ? j.name : "\(j.state.lowercased()) \(j.name)", 20), x + 270, dim)
                y += 14
            }
            for (user, secs) in outside.sorted(by: { $0.key < $1.key }) {
                text("▶ no job", x + 14, ink, mono(10, .semibold))
                text(clip(user, 10), x + 82, ink)
                text(duration(secs), x + 208, ink, mono(10, .semibold), rightAligned: true)
                text("outside Slurm", x + 220, dim)
                y += 14
            }
            let waiting = s.jobs.filter { $0.state == "PENDING" }
            if !waiting.isEmpty {
                let by = Dictionary(grouping: waiting, by: \.user).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
                text(clip("⋯ \(waiting.count) pending (\(by))", 60), x + 14, dim); y += 14
            }
        }
        separator()
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        text("updated \(f.string(from: Date()))", right, .secondaryLabelColor, mono(9), rightAligned: true)
        return y + 18
    }
}

// MARK: - Menu bar image

/// Server names in two rows (the first half on top), each in the colour of its state.
func barImage(_ servers: [Server]) -> NSImage {
    let colors: [State: NSColor] = [.unknown: .systemGray, .idle: .white, .busy: .systemGreen, .bad: .systemRed]
    func row(_ part: ArraySlice<Server>) -> NSAttributedString {
        let line = NSMutableAttributedString()
        for sv in part {
            let gap = line.length > 0 ? " " : ""
            line.append(NSAttributedString(string: gap + sv.name, attributes: [.font: mono(9.5, .bold), .foregroundColor: colors[sv.state]!]))
        }
        return line
    }
    let top = row(servers.prefix(servers.count / 2)), bottom = row(servers.dropFirst(servers.count / 2))
    let width = ceil(max(top.size().width, bottom.size().width, 20)) + 4
    let img = NSImage(size: NSSize(width: width, height: 22), flipped: false) { _ in
        top.draw(at: NSPoint(x: (width - top.size().width) / 2, y: 11))
        bottom.draw(at: NSPoint(x: (width - bottom.size().width) / 2, y: 0))
        return true
    }
    img.isTemplate = false
    return img
}

// MARK: - CLI test modes: `GpuLabBar --once` prints, `GpuLabBar --render file.png` draws the menu content,
// `--render-bar file.png` the menu bar image (on light and dark), `--terminal host` presses the Terminal button

try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

func summary(_ sv: Server) -> String {
    guard !sv.failed, let s = sv.last else { return "\(sv.name): unreachable" }
    return "\(sv.name) [\(sv.state)]: \(s.gpus.count) GPU \(s.gpus.map { "\(Int($0.temp))°C/\(Int($0.util))%" }.joined(separator: " ")), "
        + "CPU \(s.cpu.map { "\(Int($0))°C" }.joined(separator: " ")), \(s.jobs.count) jobs, \(s.procs.count) processes"
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--terminal"), args.count > i + 1 {
    openTerminal(args[i + 1])   // what the menu's button does
    exit(0)
}
if args.contains("--once") || args.contains("--render") || args.contains("--render-bar") {
    var servers = loadServers()
    for i in servers.indices { servers[i].record(fetch(servers[i].name)) }
    if let i = args.firstIndex(of: "--render-bar"), args.count > i + 1 {
        let bar = barImage(servers), w = bar.size.width + 12
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * 2) * 8, pixelsHigh: 24 * 8,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: w * 2, height: 24)
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (n, look) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
            NSAppearance(named: look)!.performAsCurrentDrawingAppearance {
                (n == 0 ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.15, alpha: 1)).setFill()
                NSRect(x: CGFloat(n) * w, y: 0, width: w, height: 24).fill()
                bar.draw(in: NSRect(x: CGFloat(n) * w + 6, y: 1, width: bar.size.width, height: 22))
            }
        }
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1]))
    } else if let i = args.firstIndex(of: "--render"), args.count > i + 1 {
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        let v = PanelView()
        v.appearance = NSAppearance(named: .aqua)
        v.update(servers)
        let scale = 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width) * scale, pixelsHigh: Int(v.bounds.height) * scale,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = v.bounds.size
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            let flipped = NSGraphicsContext(cgContext: NSGraphicsContext.current!.cgContext, flipped: true)
            flipped.cgContext.translateBy(x: 0, y: v.bounds.height)
            flipped.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = flipped
            NSColor.white.setFill(); v.bounds.fill()
            v.draw(v.bounds)
        }
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1]))
    } else {
        servers.forEach { print(summary($0)) }
    }
    exit(0)
}

// MARK: - Menu bar app

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var servers = loadServers()
    var feeds: [Feed] = []
    var menuOpen = false
    var frames: [String: Int] = [:]
    var lastLog = Date.distantPast
    let panel = PanelView()
    var watchdog: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        let content = NSMenuItem()
        content.view = panel
        menu.addItem(content)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        item.menu = menu
        redraw()
        feeds = servers.map { sv in Feed(sv.name) { [weak self] in self?.received(sv.name, $0, broken: $1) } }
        feeds.forEach { $0.start() }
        watchdog = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.feeds.forEach { $0.checkStall() }
            self?.redraw()   // a lost server turns red after a while, with no new reading to trigger it
            self?.writeLog()
        }
        RunLoop.main.add(watchdog!, forMode: .common)   // keeps running while the menu is open
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        redraw()
        feeds.forEach { $0.setFast(true) }
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        feeds.forEach { $0.setFast(false) }
    }

    func received(_ name: String, _ snapshot: Snapshot?, broken: Bool) {
        guard let i = servers.firstIndex(where: { $0.name == name }) else { return }
        servers[i].record(snapshot, broken: broken)
        if snapshot != nil { frames[name, default: 0] += 1 }
        redraw()
    }

    /// Last answers, for checking the running copy from a shell.
    func writeLog() {
        guard Date().timeIntervalSince(lastLog) >= 5 else { return }
        lastLog = Date()
        let log = "\(lastLog), menu \(menuOpen ? "open" : "closed")\n" + servers.map { "\(summary($0)), \(frames[$0.name] ?? 0) readings" }.joined(separator: "\n") + "\n"
        try? log.write(toFile: cacheDir + "/last", atomically: true, encoding: .utf8)
    }

    func redraw() {
        item.button?.image = barImage(servers)
        if menuOpen || panel.servers.isEmpty { panel.update(servers) }
    }
}

signal(SIGPIPE, SIG_IGN)   // writing to a session that just ended must not kill the app
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
