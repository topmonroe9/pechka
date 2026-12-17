// Печка — значок в строке меню: какие процессы долго грузят процессор, с кнопкой «Остановить».
import AppKit
import SwiftUI
import IOKit
import UserNotifications
import UniformTypeIdentifiers
import Darwin

// MARK: - Настройки

let idleInterval: TimeInterval = 5        // опрос, пока панель закрыта
let liveInterval: TimeInterval = 2        // опрос, пока панель открыта
let sustainedWindow: TimeInterval = 180   // сколько секунд нагрузка должна держаться
let hotThreshold: Double = 80             // % одного ядра, выше которого процесс считается горячим
let smoothWindow: TimeInterval = 10      // за сколько секунд усреднять нагрузку в списке
let listLimit = 25                        // сколько процессов показывать
let maxListHeight: CGFloat = 330          // выше — список прокручивается
let sparkPoints = 40                      // точек в графике у процесса
let overheatTemp: Double = 95             // °C на самом горячем ядре — перегрев
let overheatHold: TimeInterval = 60       // столько секунд перегрева — и приходит уведомление
let coolTemp: Double = 85                 // ниже — перегрев кончился, следующее уведомление снова можно
let alertCooldown: TimeInterval = 1800    // не чаще одного уведомления за полчаса

// MARK: - Процессы

struct Proc {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let cpuSeconds: Double
    let elapsed: Double
    /// Когда запущен; по нему видно, что pid достался другому процессу.
    let start: Double
}

func sameStart(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 3 }

/// «1-02:03:04», «347:50.37», «00:17» → секунды.
func parseClock(_ s: Substring) -> Double {
    var days = 0.0
    var rest = s
    if let dash = rest.firstIndex(of: "-") {
        days = Double(rest[..<dash]) ?? 0
        rest = rest[rest.index(after: dash)...]
    }
    var total = 0.0
    for part in rest.split(separator: ":") { total = total * 60 + (Double(part) ?? 0) }
    return days * 86400 + total
}

func ps(_ arguments: [String]) -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/ps")
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// Время процессора нужно и у системных процессов, а его отдаёт только ps (у него setuid).
/// Командные строки сюда не входят: их берём только для строк, которые показываем.
func runPS(_ pids: [pid_t]? = nil) -> [Proc] {
    let target = pids.map { ["-p", $0.map(String.init).joined(separator: ",")] } ?? ["-ax"]
    let now = Date().timeIntervalSince1970
    var result: [Proc] = []
    for line in ps(target + ["-o", "pid=,ppid=,uid=,time=,etime="]).split(separator: "\n") {
        let f = line.split(separator: " ")
        guard f.count == 5, let pid = pid_t(f[0]), let ppid = pid_t(f[1]), let uid = uid_t(f[2]) else { continue }
        let elapsed = parseClock(f[4])
        result.append(Proc(pid: pid, ppid: ppid, uid: uid, cpuSeconds: parseClock(f[3]),
                           elapsed: elapsed, start: now - elapsed))
    }
    return result
}

/// Командные строки одним вызовом ps.
func commandLines(_ pids: [pid_t]) -> [pid_t: String] {
    guard !pids.isEmpty else { return [:] }
    var result: [pid_t: String] = [:]
    for line in ps(["-ww", "-p", pids.map(String.init).joined(separator: ","), "-o", "pid=,args="]).split(separator: "\n") {
        let t = line.drop(while: { $0 == " " })
        guard let sp = t.firstIndex(of: " "), let pid = pid_t(t[..<sp]) else { continue }
        result[pid] = String(t[sp...].drop(while: { $0 == " " }))
    }
    return result
}

func executablePath(_ pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}

func workingDirectory(_ pid: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
        String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
    }
    return path.isEmpty ? nil : path
}

/// «/Applications/Claude.app/Contents/Frameworks/…» → «/Applications/Claude.app»
func outerBundle(_ executable: String) -> String? {
    guard let r = executable.range(of: ".app/Contents/") else { return nil }
    return String(executable[..<r.lowerBound]) + ".app"
}

/// Имя, под которым процесс себя запустил: у «ugrep», запущенного бинарником claude, — «ugrep».
func displayName(_ p: Proc, args: String) -> String {
    let first = args.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
    if !first.isEmpty && !first.hasPrefix("/") { return (first as NSString).lastPathComponent }
    if let path = executablePath(p.pid) { return (path as NSString).lastPathComponent }
    return (first as NSString).lastPathComponent
}

/// Ближайшее приложение среди предков — кто запустил процесс.
func launcher(_ p: Proc, byPid: [pid_t: Proc]) -> (name: String, bundle: String)? {
    var cur = byPid[p.ppid]
    var hops = 0
    while let c = cur, c.pid > 1, hops < 30 {
        if let exe = executablePath(c.pid), let bundle = outerBundle(exe) {
            return (((bundle as NSString).lastPathComponent as NSString).deletingPathExtension, bundle)
        }
        cur = byPid[c.ppid]
        hops += 1
    }
    return nil
}

func formatDuration(_ s: Double) -> String {
    let m = Int(s / 60)
    if m < 1 { return "\(Int(s)) с" }
    if m < 60 { return "\(m) мин" }
    let h = m / 60
    if h < 24 { return m % 60 == 0 ? "\(h) ч" : "\(h) ч \(m % 60) мин" }
    return "\(h / 24) д \(h % 24) ч"
}

func shortenHome(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}

// MARK: - Загрузка ядер

final class CoreSampler {
    private var prev: [(busy: UInt64, total: UInt64)] = []

    func sample() -> [Double] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var cur: [(busy: UInt64, total: UInt64)] = []
        for i in 0..<Int(count) {
            let base = i * Int(CPU_STATE_MAX)
            let tick = { (state: Int32) in UInt64(UInt32(bitPattern: info[base + Int(state)])) }
            let busy = tick(CPU_STATE_USER) + tick(CPU_STATE_SYSTEM) + tick(CPU_STATE_NICE)
            cur.append((busy, busy + tick(CPU_STATE_IDLE)))
        }
        defer { prev = cur }
        guard prev.count == cur.count else { return Array(repeating: 0, count: cur.count) }
        return zip(cur, prev).map { c, p in
            let total = Double(c.total &- p.total)
            return total > 0 ? Double(c.busy &- p.busy) / total : 0
        }
    }
}

// MARK: - Температура

/// Датчики ядер в SMC (ключи Tp*, Te*, Tf* у Apple Silicon); прав администратора не нужно.
final class ThermalSensor {
    private var conn: io_connect_t = 0
    private var keys: [UInt32] = []

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { conn = 0; return }
        guard let total = request(key: fourCC("#KEY"), command: 9).flatMap({ info in
            request(key: fourCC("#KEY"), command: 5, size: load(info, 28))
        }).map({ UInt32(bigEndian: load($0, 48)) }) else { return }
        let flt = fourCC("flt ")
        for i in 0..<total {
            guard let entry = request(key: 0, command: 8, index: i) else { continue }
            let key: UInt32 = load(entry, 0)
            guard key >> 24 == 0x54, [0x70, 0x65, 0x66].contains((key >> 16) & 0xff),   // T + p|e|f
                  let info = request(key: key, command: 9),
                  load(info, 28) as UInt32 == 4, load(info, 32) as UInt32 == flt
            else { continue }
            keys.append(key)
        }
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    /// Самое горячее ядро, °C.
    func read() -> Double? {
        let values = keys.compactMap { key -> Double? in
            guard let out = request(key: key, command: 5, size: 4) else { return nil }
            let v = Double(Float(bitPattern: load(out, 48)))
            return v > 10 && v < 130 ? v : nil
        }
        return values.max()
    }

    private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    private func load(_ b: [UInt8], _ offset: Int) -> UInt32 { b.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) } }

    /// Структура SMCKeyData_t (80 байт): key@0, dataSize@28, dataType@32, result@40, data8@42, data32@44, bytes@48.
    private func request(key: UInt32, command: UInt8, size: UInt32 = 0, index: UInt32 = 0) -> [UInt8]? {
        guard conn != 0 else { return nil }
        var input = [UInt8](repeating: 0, count: 80)
        input.withUnsafeMutableBytes { p in
            p.storeBytes(of: key, toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: size, toByteOffset: 28, as: UInt32.self)
            p.storeBytes(of: command, toByteOffset: 42, as: UInt8.self)
            p.storeBytes(of: index, toByteOffset: 44, as: UInt32.self)
        }
        var output = [UInt8](repeating: 0, count: 80)
        var outSize = 80
        let r = input.withUnsafeBytes { i in
            output.withUnsafeMutableBytes { o in
                IOConnectCallStructMethod(conn, 2, i.baseAddress, 80, o.baseAddress, &outSize)
            }
        }
        return r == KERN_SUCCESS && output[40] == 0 ? output : nil
    }
}

// MARK: - Наблюдение

struct Sample { let wall: Double; let cpu: Double }

struct ProcRow: Identifiable {
    let id: pid_t
    let name: String
    let args: String
    var percent: Double
    let sustained: Bool
    var history: [Double]
    let elapsed: Double
    let launcher: String?
    let iconPath: String?
    let cwd: String?
    var killable: Bool
    var gone = false
    var start: Double = 0
}

/// То, что не меняется, пока процесс жив.
struct Meta { let start: Double; let args: String; let name: String; let launcher: String?; let iconPath: String?; let killable: Bool }

final class Monitor: ObservableObject {
    /// Сначала долго грузящие, потом по средней нагрузке за `smoothWindow`.
    @Published var rows: [ProcRow] = []
    @Published var cores: [Double] = []
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    @Published var temperature: Double?
    @Published var errors: [pid_t: String] = [:]
    /// Пока курсор над списком, порядок и состав строк не меняются — только цифры.
    private(set) var pinned: [pid_t]?
    private var live: [ProcRow] = []
    private var prevOrder: [pid_t] = []

    private var history: [pid_t: [Sample]] = [:]
    private var meta: [pid_t: Meta] = [:]
    private let coreSampler = CoreSampler()
    private lazy var sensor = ThermalSensor()
    private let selfPid = getpid()

    var total: Double { cores.isEmpty ? 0 : cores.reduce(0, +) / Double(cores.count) }
    var worstHot: Double? { live.first(where: { $0.sustained })?.percent }
    var busiest: ProcRow? { live.max { $0.percent < $1.percent } }
    var overheated: Bool { (temperature ?? 0) >= overheatTemp || thermal == .serious || thermal == .critical }
    var cooled: Bool { (temperature ?? 0) < coolTemp && thermal != .serious && thermal != .critical }

    func pin() { if pinned == nil { pinned = rows.map(\.id) } }
    func unpin() {
        guard pinned != nil else { return }
        pinned = nil
        rows = live
    }

    func tick() {
        let now = Date().timeIntervalSince1970
        let procs = runPS()
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        cores = coreSampler.sample()
        thermal = ProcessInfo.processInfo.thermalState
        temperature = sensor.read()

        struct Stat { let proc: Proc; let avg: Double; let sustained: Double?; let series: [Double] }
        var stats: [pid_t: Stat] = [:]
        var fresh: [pid_t: [Sample]] = [:]

        for p in procs where p.pid != selfPid {
            var h = history[p.pid] ?? []
            if let last = h.last, p.cpuSeconds < last.cpu { h = [] }   // pid достался другому процессу
            h.append(Sample(wall: now, cpu: p.cpuSeconds))
            h.removeAll { now - $0.wall > sustainedWindow + idleInterval * 2 }
            fresh[p.pid] = h

            var series: [Double] = []
            for i in h.indices.dropFirst() where h[i].wall > h[i - 1].wall {
                series.append((h[i].cpu - h[i - 1].cpu) / (h[i].wall - h[i - 1].wall) * 100)
            }
            // средняя за последние ~10 секунд: одиночные всплески не двигают строки
            var avg = 0.0
            if let base = h.last(where: { now - $0.wall >= smoothWindow }) ?? h.first, now > base.wall {
                avg = (p.cpuSeconds - base.cpu) / (now - base.wall) * 100
            }

            var sustained: Double?
            if let first = h.first, now - first.wall >= sustainedWindow {
                let a = (p.cpuSeconds - first.cpu) / (now - first.wall) * 100
                if a >= hotThreshold { sustained = a }
            } else if h.count >= 2, p.elapsed >= sustainedWindow, avg >= hotThreshold {
                // истории ещё мало (Печка только запущена) — берём среднее за всю жизнь процесса
                let a = p.cpuSeconds / p.elapsed * 100
                if a >= hotThreshold { sustained = a }
            }
            stats[p.pid] = Stat(proc: p, avg: avg, sustained: sustained, series: Array(series.suffix(sparkPoints)))
        }
        history = fresh
        meta = meta.filter { m in byPid[m.key].map { sameStart($0.start, m.value.start) } ?? false }

        var lines: [pid_t: String] = [:]
        func row(_ s: Stat) -> ProcRow {
            let p = s.proc
            let m: Meta
            if let cached = meta[p.pid] { m = cached } else {
                let args = lines[p.pid] ?? ""
                let name = displayName(p, args: args)
                let from = launcher(p, byPid: byPid)
                m = Meta(start: p.start, args: args, name: name,
                         launcher: from?.name == name ? nil : from?.name,
                         iconPath: executablePath(p.pid).flatMap(outerBundle) ?? from?.bundle,
                         killable: p.uid == getuid())
                meta[p.pid] = m
            }
            return ProcRow(id: p.pid, name: m.name, args: m.args,
                           percent: s.sustained ?? s.avg, sustained: s.sustained != nil,
                           history: s.series, elapsed: p.elapsed,
                           launcher: m.launcher, iconPath: m.iconPath,
                           cwd: workingDirectory(p.pid).map(shortenHome), killable: m.killable, start: p.start)
        }

        let order = { (a: Stat, b: Stat, ka: Double, kb: Double) in ka != kb ? ka > kb : a.proc.pid < b.proc.pid }
        let hot = stats.values.filter { $0.sustained != nil }.sorted { order($0, $1, $0.sustained!, $1.sustained!) }
        // Начинаем с прежнего порядка; строка обгоняет соседа, только если грузит заметно сильнее.
        let rank = Dictionary(prevOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var rest = stats.values.filter { $0.sustained == nil && $0.avg >= 1 }
            .sorted { (rank[$0.proc.pid] ?? Int.max, -$0.avg, $0.proc.pid) < (rank[$1.proc.pid] ?? Int.max, -$1.avg, $1.proc.pid) }
        var swapped = true
        while swapped {
            swapped = false
            for i in rest.indices.dropFirst() where rest[i].avg > rest[i - 1].avg * 1.3 + 2 {
                rest.swapAt(i, i - 1)
                swapped = true
            }
        }
        prevOrder = rest.map(\.proc.pid)
        let shown = hot + rest.prefix(max(0, listLimit - hot.count))
        lines = commandLines(shown.map(\.proc.pid).filter { meta[$0] == nil })
        live = shown.map(row)

        if let pinned {
            let old = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            rows = pinned.compactMap { pid in
                if let s = stats[pid], sameStart(s.proc.start, old[pid]?.start ?? s.proc.start) { return row(s) }
                guard var r = old[pid] else { return nil }
                r.gone = true
                r.killable = false
                return r
            }
        } else {
            rows = live
        }
        errors = errors.filter { byPid[$0.key] != nil }
    }

    func stop(_ row: ProcRow) {
        errors[row.id] = nil
        // pid мог достаться другому процессу
        guard let cur = runPS([row.id]).first, sameStart(cur.start, row.start) else { tick(); return }
        if kill(row.id, SIGTERM) != 0 {
            errors[row.id] = "Не получилось остановить: " + (errno == EPERM ? "нет прав" : String(cString: strerror(errno)))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.tick() }
        // не ушёл сам за 3 секунды — останавливаем принудительно
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if let cur = runPS([row.id]).first, sameStart(cur.start, row.start) { kill(row.id, SIGKILL) }
            self?.tick()
        }
    }
}

// MARK: - Цвета

/// 0 — тёплый жёлтый, 1 — красный.
func heat(_ f: Double) -> Color {
    let x = min(max(f, 0), 1)
    return Color(hue: 0.13 * (1 - x), saturation: 0.6 + 0.3 * x, brightness: 0.97)
}

func percentColor(_ p: Double) -> Color { p < 20 ? .secondary : heat((p - 20) / 180) }

func temperatureColor(_ t: Double) -> Color { t < 60 ? .primary : heat((t - 60) / 35) }

let flameGradient = LinearGradient(colors: [heat(0), heat(0.55), heat(1)], startPoint: .bottom, endPoint: .top)

enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(_ path: String?) -> NSImage {
        let key = path ?? ""
        if let i = cache[key] { return i }
        let img = path.map { NSWorkspace.shared.icon(forFile: URL(fileURLWithPath: $0).resolvingSymlinksInPath().path) } ?? NSWorkspace.shared.icon(for: .unixExecutable)
        cache[key] = img
        return img
    }
}

// MARK: - Панель

struct ListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct PopoverView: View {
    @ObservedObject var monitor: Monitor
    var onQuit: () -> Void
    var scrollable = true
    @State private var expanded: pid_t?
    @State private var confirming: pid_t?
    @State private var listHeight: CGFloat = 0
    @State private var quitHover = false

    init(monitor: Monitor, onQuit: @escaping () -> Void, scrollable: Bool = true,
         expanded: pid_t? = nil, confirming: pid_t? = nil) {
        self.monitor = monitor
        self.onQuit = onQuit
        self.scrollable = scrollable
        _expanded = State(initialValue: expanded)
        _confirming = State(initialValue: confirming)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(0.6)
            if monitor.rows.isEmpty {
                Text("Нагрузки нет")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else if scrollable {
                ScrollView {
                    list.background(GeometryReader { g in
                        Color.clear.preference(key: ListHeightKey.self, value: g.size.height)
                    })
                }
                .frame(height: min(listHeight > 0 ? listHeight : CGFloat(monitor.rows.count) * 46 + 12, maxListHeight))
                .onPreferenceChange(ListHeightKey.self) { listHeight = $0 }
                .onHover { inside in inside ? monitor.pin() : monitor.unpin() }
            } else {
                list
            }
        }
        .frame(width: 430)
        .animation(.easeOut(duration: 0.2), value: expanded)
        .animation(.easeOut(duration: 0.2), value: confirming)
    }

    private var list: some View {
        VStack(spacing: 2) {
            ForEach(monitor.rows) { row in
                ProcessRowView(row: row, error: monitor.errors[row.id],
                               expanded: $expanded, confirming: $confirming,
                               onStop: { monitor.stop($0); confirming = nil })
            }
        }
        .padding(6)
        .animation(.easeInOut(duration: 0.3), value: monitor.rows.map(\.id))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text("\(Int((monitor.total * 100).rounded()))%")
                        .foregroundStyle(monitor.total < 0.25 ? Color.primary : heat(monitor.total))
                    if let t = monitor.temperature {
                        Text("\(Int(t.rounded()))°")
                            .foregroundStyle(temperatureColor(t))
                    }
                }
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                Text("процессор")
                    .font(.caption).foregroundStyle(.secondary)
                if let label = thermalLabel {
                    Label(label, systemImage: "thermometer.high")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.16)))
                        .foregroundStyle(.red)
                        .padding(.top, 8)
                }
            }
            Spacer()
            Burners(loads: monitor.cores).padding(.top, 5)
            Button(action: onQuit) {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(quitHover ? Color.primary : Color.secondary.opacity(0.5))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .onHover { quitHover = $0 }
            .help("Выйти")
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 12)
    }

    private var thermalLabel: String? {
        switch monitor.thermal {
        case .fair: return "Перегрев: лёгкий"
        case .serious: return "Перегрев: сильный"
        case .critical: return "Перегрев: критический"
        default: return nil
        }
    }
}

/// Ядра процессора — как конфорки: чем выше пламя, тем сильнее загружено.
struct Burners: View {
    let loads: [Double]
    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(loads.enumerated()), id: \.offset) { _, load in
                ZStack(alignment: .bottom) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(flameGradient)
                        .frame(height: max(4, 36 * load))
                        .opacity(0.35 + 0.65 * load)
                }
                .frame(width: 8, height: 36)
                .animation(.easeOut(duration: 0.6), value: load)
            }
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let color: Color
    var body: some View {
        GeometryReader { g in
            let top = max(values.max() ?? 0, 100)
            let step = g.size.width / CGFloat(sparkPoints - 1)
            let offset = sparkPoints - values.count
            let pts = values.enumerated().map { i, v in
                CGPoint(x: CGFloat(i + offset) * step, y: g.size.height * (1 - CGFloat(v / top)))
            }
            ZStack {
                if let first = pts.first, let last = pts.last {
                    Path { p in
                        p.move(to: CGPoint(x: first.x, y: g.size.height))
                        pts.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: last.x, y: g.size.height))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                    Path { p in
                        p.move(to: first)
                        pts.dropFirst().forEach { p.addLine(to: $0) }
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

struct PillButtonStyle: ButtonStyle {
    var fill: Color
    var foreground: Color = .white
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 11).padding(.vertical, 4)
            .background(Capsule().fill(fill.opacity(configuration.isPressed ? 0.7 : 1)))
            .foregroundStyle(foreground)
    }
}

struct ProcessRowView: View {
    let row: ProcRow
    let error: String?
    @Binding var expanded: pid_t?
    @Binding var confirming: pid_t?
    let onStop: (ProcRow) -> Void
    @State private var hover = false
    @State private var stopHover = false

    private var color: Color { row.sustained ? heat((row.percent - 20) / 180) : percentColor(row.percent) }
    private var subtitle: String {
        if row.gone { return "завершён" }
        return [formatDuration(row.elapsed), row.launcher.map { "из \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(nsImage: IconCache.icon(row.iconPath))
                    .resizable().interpolation(.high)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Sparkline(values: row.history, color: row.percent < 20 ? Color.secondary : color)
                    .frame(width: 56, height: 22)
                if row.sustained && !row.gone {
                    Image(systemName: "flame.fill").font(.system(size: 11)).foregroundStyle(color)
                }
                Text(row.gone ? "—" : "\(Int(row.percent.rounded()))%")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .frame(minWidth: 50, alignment: .trailing)
                if row.killable {
                    Button { confirming = row.id } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(stopHover ? Color.red : Color.secondary.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .frame(width: 22)
                    .onHover { stopHover = $0 }
                    .help("Остановить")
                } else {
                    Color.clear.frame(width: 22, height: 19)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { expanded = expanded == row.id ? nil : row.id }

            if confirming == row.id && !row.gone {
                confirmStrip
            } else if expanded == row.id {
                details
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.leading, 38)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hover ? Color.primary.opacity(0.06) : row.sustained ? Color.orange.opacity(0.09) : .clear)
        )
        .opacity(row.gone ? 0.45 : 1)
        .onHover { hover = $0 }
    }

    private var confirmStrip: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Остановить \(row.name)?").font(.system(size: 12, weight: .semibold))
                Text("Несохранённое в нём пропадёт.").font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
            Spacer(minLength: 4)
            Button("Отмена") { confirming = nil }
                .buttonStyle(PillButtonStyle(fill: Color.primary.opacity(0.08), foreground: .primary))
            Button("Остановить") { onStop(row) }
                .buttonStyle(PillButtonStyle(fill: .red))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.red.opacity(0.1)))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(verbatim: "PID \(row.id)")
                if let cwd = row.cwd {
                    Text("·")
                    Text(cwd).lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Text(row.args)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(3)
                .textSelection(.enabled)
            Button("Скопировать команду") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.args, forType: .string)
            }
            .buttonStyle(PillButtonStyle(fill: Color.primary.opacity(0.08), foreground: .primary))
            .padding(.top, 2)
        }
        .padding(.leading, 38)
    }
}

// MARK: - Строка меню

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    private let monitor = Monitor()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var lastTick: Date = .distantPast
    private var overheatSince: Date?
    private var alertArmed = true
    private var lastAlert: Date = .distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle(_:))
        item.button?.imagePosition = .imageLeading
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refresh() }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let interval = self.popover.isShown ? liveInterval : idleInterval
            if Date().timeIntervalSince(self.lastTick) >= interval { self.refresh() }
        }
        timer.tolerance = 0.5   // система может будить Печку вместе с другими
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refresh() {
        lastTick = Date()
        monitor.tick()
        updateIcon()
        checkOverheat()
    }

    /// Перегрев держится `overheatHold` секунд — одно уведомление; следующее — только после остывания.
    private func checkOverheat() {
        let now = Date()
        guard monitor.overheated else {
            overheatSince = nil
            if monitor.cooled { alertArmed = true }
            return
        }
        let since = overheatSince ?? now
        overheatSince = since
        guard alertArmed, now.timeIntervalSince(since) >= overheatHold,
              now.timeIntervalSince(lastAlert) >= alertCooldown else { return }
        alertArmed = false
        lastAlert = now
        postOverheatAlert(monitor)
    }

    private func symbol(_ name: String, color: NSColor?) -> NSImage? {
        var img = NSImage(systemSymbolName: name, accessibilityDescription: "Печка")
        if let color {
            img = img?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        return img
    }

    private var shownIcon = ""

    /// Значок перерисовывается, только когда что-то на нём поменялось.
    private func updateIcon() {
        guard let button = item.button else { return }
        let (name, color, title): (String, NSColor?, String)
        if monitor.overheated {
            (name, color, title) = ("thermometer.high", .systemRed, monitor.temperature.map { " \(Int($0.rounded()))°" } ?? "")
        } else if let worst = monitor.worstHot {
            (name, color, title) = ("flame.fill", .systemOrange, " \(Int(worst.rounded()))%")
        } else {
            (name, color, title) = ("flame", nil, "")
        }
        let key = name + title
        guard key != shownIcon else { return }
        shownIcon = key
        button.image = symbol(name, color: color)
        button.title = title
    }

    func popoverDidClose(_ notification: Notification) {
        monitor.unpin()
        popover.contentViewController = nil   // закрытая панель не пересчитывается
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            if self?.popover.isShown == false { self?.showPopover() }
        }
        completionHandler()
    }

    @objc private func toggle(_ sender: Any?) {
        if popover.isShown { popover.performClose(sender); return }
        showPopover()
    }

    private func showPopover() {
        guard let button = item.button else { return }
        refresh()
        let host = NSHostingController(rootView: PopoverView(monitor: monitor, onQuit: { NSApp.terminate(nil) }))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }
}

func postOverheatAlert(_ monitor: Monitor) {
    let content = UNMutableNotificationContent()
    content.title = monitor.temperature.map { "Перегрев · \(Int($0.rounded()))°" } ?? "Перегрев"
    if let top = monitor.busiest, top.percent >= 50 {
        content.body = "Больше всех грузит \(top.name) — \(Int(top.percent.rounded()))%"
    }
    content.sound = .default
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "overheat", content: content, trigger: nil))
}

// MARK: - Картинка: Pechka --snapshot out.png [dark|light] [live] [hot] [expand|confirm]

extension Monitor {
    func loadDemo(overheated: Bool) {
        cores = [0.98, 0.99, 0.97, 0.46, 0.31, 0.22, 0.12, 0.27, 0.08, 0.17]
        thermal = overheated ? .serious : .nominal
        temperature = overheated ? 94 : 47
        func wave(_ base: Double, _ amp: Double, _ seed: Int) -> [Double] {
            (0..<sparkPoints).map { i in max(0, base + amp * sin(Double(i + seed) / 2.7) + Double((i * 37 + seed) % 9) - 4) }
        }
        rows = [
            ProcRow(id: 14526, name: "ugrep", args: "ugrep -rhoi -E [^ \"']*(esrgan|upscayl|swinir)[^ \"']* ~/.codex/sessions",
                    percent: 298, sustained: true, history: wave(285, 10, 0), elapsed: 7061,
                    launcher: "claude", iconPath: "/Applications/Claude.app", cwd: "~/projects/demo", killable: true),
            ProcRow(id: 412, name: "WindowServer", args: "WindowServer -daemon", percent: 16, sustained: false,
                    history: wave(14, 5, 3), elapsed: 270000, launcher: nil, iconPath: nil, cwd: nil, killable: false),
            ProcRow(id: 34922, name: "Safari", args: "/Applications/Safari.app/Contents/MacOS/Safari", percent: 9, sustained: false,
                    history: wave(6, 4, 7), elapsed: 105000, launcher: nil, iconPath: "/Applications/Safari.app", cwd: "/", killable: true),
            ProcRow(id: 62267, name: "Telegram", args: "/Applications/Telegram.app/Contents/MacOS/Telegram", percent: 4, sustained: false,
                    history: wave(3, 2, 11), elapsed: 260000, launcher: nil, iconPath: "/Applications/Telegram.app", cwd: "/", killable: true),
            ProcRow(id: 581, name: "mds_stores", args: "/System/Library/Frameworks/CoreServices.framework/mds_stores", percent: 3, sustained: false,
                    history: wave(3, 3, 5), elapsed: 270000, launcher: nil, iconPath: nil, cwd: nil, killable: false),
        ]
    }
}

@MainActor
func renderSnapshot(to path: String, options: [String]) -> Never {
    let dark = !options.contains("light")
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let monitor = Monitor()
    if options.contains("live") {
        monitor.tick(); sleep(2); monitor.tick()
    } else {
        monitor.loadDemo(overheated: options.contains("hot"))
    }
    let view = PopoverView(monitor: monitor, onQuit: {}, scrollable: false,
                           expanded: options.contains("expand") ? 14526 : nil,
                           confirming: options.contains("confirm") ? 14526 : nil)
        .background(dark ? Color(white: 0.17) : Color(white: 0.97))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, dark ? .dark : .light)
        .padding(24)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    guard let img = renderer.nsImage, let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]),
          (try? png.write(to: URL(fileURLWithPath: path))) != nil
    else { FileHandle.standardError.write("не удалось сохранить \(path)\n".data(using: .utf8)!); exit(1) }
    exit(0)
}

// MARK: - Запуск

let app = NSApplication.shared
let arguments = CommandLine.arguments
// Pechka --notify: прислать пробное уведомление о перегреве по текущим цифрам
if arguments.contains("--notify") {
    let center = UNUserNotificationCenter.current()
    let monitor = Monitor()
    monitor.tick(); sleep(2); monitor.tick()
    let done = DispatchSemaphore(value: 0)
    center.requestAuthorization(options: [.alert, .sound]) { granted, error in
        print("разрешено:", granted, error.map { "\($0)" } ?? "")
        done.signal()
    }
    done.wait()
    postOverheatAlert(monitor)
    sleep(2)
    center.getDeliveredNotifications { list in print("доставлено:", list.count); done.signal() }
    done.wait()
    exit(0)
}
if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
    MainActor.assumeIsolated {
        renderSnapshot(to: arguments[i + 1], options: Array(arguments.dropFirst(i + 2)))
    }
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
