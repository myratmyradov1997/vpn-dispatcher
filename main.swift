import AppKit
import Foundation

// VPN-dispatcher — menubar-приложение.
// Данные нод/панелей берутся из ~/.config/vpn-dispatcher/config.json;
// если его нет — используются placeholder-серверы (example.com) из этого файла.
// Сетевые пробы: только через реальный NIC (ipconfig getifaddr en*), не через
// route default — при VPN TUN ответы подделываются (ping 0.3 мс фальш).

struct Server {
    let name: String
    let host: String
    let role: String
    init(name: String, host: String, role: String) { self.name = name; self.host = host; self.role = role }
}

struct AppConfig {
    var servers: [Server] = [
        Server(name: "example", host: "example.com", role: "пример")
    ]
    var panels: [(String, String)] = [("Example", "https://example.com/")]
    var paths: (log: String, problems: String, checker: String) = (
        NSHomeDirectory() + "/automation/logs/health.log",
        NSHomeDirectory() + "/automation/logs/health-last-problem.txt",
        NSHomeDirectory() + "/automation/server_health.py"
    )

    var switches: [SwitchConfig] = []
    // пункты меню, запускающие свою команду: название и программа с аргументами
    var actions: [(title: String, command: [String])] = []

    static func load() -> AppConfig {
        var c = AppConfig()
        let cfgPath = NSHomeDirectory() + "/.config/vpn-dispatcher/config.json"
        guard let data = FileManager.default.contents(atPath: cfgPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return c }
        if let list = obj["servers"] as? [[String: String]] {
            c.servers = list.filter { $0["host"] != nil }.map {
                Server(name: $0["name"] ?? "?", host: $0["host"]!, role: $0["role"] ?? "")
            }
        }
        if let panels = obj["panels"] as? [[String: String]] {
            c.panels = panels.compactMap { p in
                guard let t = p["title"], let u = p["url"] else { return nil }
                return (t, u)
            }
        }
        if let paths = obj["paths"] as? [String: String] {
            c.paths.log = paths["log"] ?? c.paths.log
            c.paths.problems = paths["problems"] ?? c.paths.problems
            c.paths.checker = paths["checker"] ?? c.paths.checker
        }
        c.switches = (obj["switches"] as? [[String: Any]] ?? []).compactMap(SwitchConfig.init)
        c.actions = (obj["actions"] as? [[String: Any]] ?? []).compactMap { a in
            guard let t = a["title"] as? String, let cmd = a["command"] as? [String], !cmd.isEmpty else { return nil }
            return (t, cmd.map { $0.hasPrefix("~/") ? NSHomeDirectory() + $0.dropFirst() : $0 })
        }
        return c
    }
}

let config = AppConfig.load()

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let queue = DispatchQueue.global(qos: .utility)
    // host -> ("12,3 мс" | "нет ответа" | "проверяется…")
    var results:[String: String] = [:]
    var serverItems: [NSMenuItem] = []
    var headerItem: NSMenuItem!
    var statusItemTitle = ""
    var problemsItem: NSMenuItem!
    let switches = config.switches.map(SwitchController.init)

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🛰 …"
        statusItem.menu = makeMenu()
        statusItem.menu?.delegate = self
        // только когда меню готово: обновление трогает и строки серверов
        switches.forEach { $0.onChange = { [weak self] in self?.updateItems() } }
        refreshAll()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshAll()
        }
    }

    // MARK: построение меню

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "VPN-dispatcher", action: nil, keyEquivalent: ""))
        headerItem = NSMenuItem(title: "Обновляется…", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())

        for s in switches {
            s.addItems(to: menu)
            menu.addItem(.separator())
        }

        for (i, a) in config.actions.enumerated() {
            let item = NSMenuItem(title: a.title, action: #selector(runAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            menu.addItem(item)
        }
        if !config.actions.isEmpty { menu.addItem(.separator()) }

        for s in config.servers {
            let item = NSMenuItem(title: "\(s.name) — проверяется…", action: #selector(openServer(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s.host
            item.toolTip = "\(s.role) · \(s.host)"
            serverItems.append(item)
            menu.addItem(item)
        }
        menu.addItem(.separator())

        problemsItem = NSMenuItem(title: "Проблемы: проверяются…", action: nil, keyEquivalent: "")
        problemsItem.isEnabled = false
        menu.addItem(problemsItem)

        let run = NSMenuItem(title: "Проверить серверы сейчас (health-check)", action: #selector(runChecker(_:)), keyEquivalent: "r")
        run.target = self
        menu.addItem(run)

        menu.addItem(.separator())
        for (title, url) in config.panels {
            let it = NSMenuItem(title: "Открыть: \(title)", action: #selector(openURL(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = url
            menu.addItem(it)
        }
        let logIt = NSMenuItem(title: "Открыть лог health-check", action: #selector(openLog(_:)), keyEquivalent: "")
        logIt.target = self
        menu.addItem(logIt)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Закрыть диспетчер", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        return menu
    }

    // при открытии меню — не тормозим: читаем файлы проблемы
    func menuWillOpen(_ menu: NSMenu) {
        refreshProblemsOnly()
        switches.forEach { $0.refresh() }
    }

    // MARK: actions

    // команда идёт в фоне; пока не закончилась, пункт нажать нельзя
    @objc func runAction(_ sender: NSMenuItem) {
        guard sender.action != nil, config.actions.indices.contains(sender.tag) else { return }
        let a = config.actions[sender.tag]
        sender.action = nil
        sender.title = "⏳ " + a.title
        queue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: a.command[0])
            p.arguments = Array(a.command.dropFirst())
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            var text = "", ok = false
            do {
                try p.run()
                let limit = DispatchWorkItem { p.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: limit)
                text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                limit.cancel()
                ok = p.terminationStatus == 0
            } catch { text = error.localizedDescription }
            let tail = text.split(separator: "\n").suffix(8).joined(separator: "\n")
            DispatchQueue.main.async {
                sender.title = a.title
                sender.action = #selector(AppDelegate.runAction(_:))
                let alert = NSAlert()
                alert.messageText = ok ? a.title : "Не получилось: \(a.title)"
                alert.informativeText = tail.isEmpty ? "Готово." : tail
                alert.alertStyle = ok ? .informational : .warning
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc func openURL(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? String {
            NSWorkspace.shared.open(URL(string: url)!)
        }
    }
    @objc func openLog(_ sender: NSMenuItem) {
        NSWorkspace.shared.open(URL(fileURLWithPath: config.paths.log))
    }
    @objc func openServer(_ sender: NSMenuItem) {
        if let host = sender.representedObject as? String { pingOnce(host) }
    }
    @objc func runChecker(_ sender: NSMenuItem) {
        statusItem.button?.title = "🛰 ⏳"
        queue.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [config.paths.checker]
            try? p.run()
            p.waitUntilExit()
            DispatchQueue.main.async { self?.refreshAll(forceOwnFlag: true) }
        }
    }

    // MARK: сеть

    /// Реальный интерфейс (enX) с IPv4 — не TUN VPN (Karing подделывает ответы).
    func realNIC() -> (iface: String, ip: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        p.arguments = ["-l"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        guard let _ = try? p.run() else { return ("en0", ipconfigGetIf("en0") ?? "") }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let all = String(data: data, encoding: .utf8)?.split(separator: " ").map(String.init) ?? []
        let candidates = all.filter { $0.hasPrefix("en") }
        var best: (String, String)?
        for name in candidates {
            guard let ip = ipconfigGetIf(name), !ip.isEmpty else { continue }
            if name == "en0" { return (name, ip) }
            if best == nil { best = (name, ip) }
        }
        return best
    }

    func ipconfigGetIf(_ name: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
        p.arguments = ["getifaddr", name]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        guard let _ = try? p.run() else { return nil }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    /// Проба хоста: ICMP через enX; при отсутствии ответа — TCP-22 (ssh): обратная привязка к реальному интерфейсу.
    /// Возвращает "12,3 мс" | "ssh ok" | "нет ответа".
    func probe(_ host: String) -> String {
        let nic = realNIC()
        if let nic = nic {
            // 1) ICMP
            if let data = runCmd("/sbin/ping", ["-c", "1", "-W", "3000", "-b", nic.iface, host]) {
                var ms: String?
                for line in data.split(separator: "\n") where line.contains("time=") {
                    if let r = line.range(of: "time=[0-9.]+", options: .regularExpression) {
                        ms = String(line[r].dropFirst(5))
                    }
                }
                if let ms { return "\(ms) мс" }
            }
            // 2) TCP 22 c привязкой источника к en0 (боевой запас)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            p.arguments = ["-s", nic.ip, "-G", "3", "-z", host, "22"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                p.waitUntilExit()
                if p.terminationStatus == 0 { return "ssh ok" }
            }
        }
        return "нет ответа"
    }

    func runCmd(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? nil
    }

    func pingOnce(_ host: String) {
        results[host] = "проверяется…"
        updateItems()
        queue.async { [weak self] in
            let val = self?.probe(host) ?? "нет ответа"
            DispatchQueue.main.async {
                self?.results[host] = val
                self?.updateItems()
            }
        }
    }

    func refreshAll(forceOwnFlag: Bool = false) {
        let group = DispatchGroup()
        queue.async { [weak self] in
            guard let self else { return }
            for s in config.servers {
                group.enter()
                self.queue.async {
                    let val = self.probe(s.host)
                    DispatchQueue.main.async {
                        self.results[s.host] = val
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                self.updateItems()
                self.headerItem.title = "Проверка: \(Self.now())"
            }
        }
        refreshProblemsOnly()
        switches.forEach { $0.refresh() }
    }

    func refreshProblemsOnly() {
        var text = "Проблем нет ✔️"
        if let s = try? String(contentsOfFile: config.paths.problems, encoding: .utf8), !s.isEmpty {
            let lines = s.split(separator: "\n")
            text = "Проблемы: \(lines.count) — " + (lines.first.map(String.init) ?? "")
        }
        problemsItem.title = text
    }

    func menubarTitle() -> String {
        let vals = results.values
        if vals.isEmpty { return "🛰 …" }
        let isOk = { (v: String) in v.hasSuffix("мс") || v.hasPrefix("ssh") }
        let ok = vals.filter(isOk).count
        if ok == vals.count { return "🛰 🟢" }
        if ok == 0 { return "🛰 🔴" }
        return "🛰 🟠"
    }

    static func now() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: Date())
    }

    func updateItems() {
        for (i, s) in config.servers.enumerated() {
            let val = results[s.host] ?? "проверяется…"
            let dot = (val.hasSuffix("мс") || val.hasPrefix("ssh")) ? "🟢" : (val == "нет ответа" ? "🔴" : "⏳")
            serverItems[i].title = "\(dot) \(s.name) — \(val) · \(s.role)"
        }
        statusItem.button?.title = ([menubarTitle()] + switches.map(\.icon)).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: переключатели
// Переключатель — это файл с одним словом, который читает другая программа. Его можно менять
// на этом Mac и по ssh на других. Что именно переключается, описано в config.json → switches.

struct SwitchConfig {
    struct Option { let value, title, icon: String }
    struct Place { let title: String; let ssh: String? }
    let title, file: String
    let options: [Option]       // первый вариант действует, если файла нет или слово незнакомое
    let places: [Place]         // первое место — этот Mac
    let service: String?
    let port: Int?

    init?(_ o: [String: Any]) {
        guard let title = o["title"] as? String, let file = o["file"] as? String else { return nil }
        self.title = title
        self.file = file
        options = (o["options"] as? [[String: String]] ?? []).compactMap { d in
            d["value"].map { Option(value: $0, title: d["title"] ?? $0, icon: d["icon"] ?? "") }
        }
        let list = (o["places"] as? [[String: String]] ?? []).map { Place(title: $0["title"] ?? $0["ssh"] ?? "?", ssh: $0["ssh"]) }
        places = list.isEmpty ? [Place(title: "Этот Mac", ssh: nil)] : list
        service = o["service"] as? String
        port = o["port"] as? Int
        if options.count < 2 { return nil }
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Команда для sh: при необходимости записать слово (сначала рядом, потом одним движением на место), затем прочитать.
    func script(set value: String?) -> String {
        let path = file.hasPrefix("~/") ? "\"$HOME\"/" + Self.quoted(String(file.dropFirst(2))) : Self.quoted(file)
        var lines = ["f=\(path)"]
        if let value {
            lines.append("umask 077; mkdir -p \"$(dirname \"$f\")\" && printf %s \(Self.quoted(value)) > \"$f.$$\" && mv -f \"$f.$$\" \"$f\" || { rm -f \"$f.$$\"; exit 3; }")
        }
        lines.append("printf 'value=%s\\n' \"$(cat \"$f\" 2>/dev/null)\"")
        if let port { lines.append("/usr/bin/nc -z -w 1 127.0.0.1 \(port) >/dev/null 2>&1 && echo service=up || echo service=down") }
        return lines.joined(separator: "; ")
    }

    struct Answer: Equatable { var option: Int; var service: Bool? }

    func parse(_ text: String) -> Answer? {
        var value: String?, service: Bool?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("value="), value == nil { value = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
            if line == "service=up" { service = true }
            if line == "service=down" { service = false }
        }
        return value.map { v in Answer(option: options.firstIndex { $0.value == v } ?? 0, service: service) }
    }

    /// Долгий вызов, только из фоновой очереди. nil — нет связи или не записалось.
    func ask(_ place: Place, set value: String? = nil, home: String? = nil, limit: TimeInterval = 10) -> Answer? {
        let p = Process()
        if let host = place.ssh {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "--", host, script(set: value)]
        } else {
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script(set: value)]
        }
        if let home { p.environment = ["HOME": home, "PATH": "/usr/bin:/bin"] }
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: stop)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        stop.cancel()
        return p.terminationStatus == 0 ? parse(String(decoding: data, as: UTF8.self)) : nil
    }
}

final class SwitchController: NSObject {
    enum State: Equatable { case asking, changing, away, known(SwitchConfig.Answer) }
    let c: SwitchConfig
    var states: [State]
    var onChange: () -> Void = {}
    private let queues: [DispatchQueue]
    private var asking: Set<Int> = []
    private var items: [NSMenuItem] = []
    private let allItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let serviceItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    init(_ c: SwitchConfig) {
        self.c = c
        states = c.places.map { _ in .asking }
        queues = c.places.indices.map { DispatchQueue(label: "switch.\($0)", qos: .userInitiated) }
    }

    /// Значок режима этого Mac для строки меню.
    var icon: String {
        guard case .known(let a) = states[0] else { return "" }
        return a.service == false ? "⚠️" : c.options[a.option].icon
    }

    func addItems(to menu: NSMenu) {
        for i in c.places.indices {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.target = self
            item.tag = i
            items.append(item)
            menu.addItem(item)
        }
        allItem.target = self
        if c.places.count > 1 { menu.addItem(allItem) }
        if c.port != nil { menu.addItem(serviceItem) }
        draw()
    }

    private func option(_ i: Int) -> Int? { if case .known(let a) = states[i] { return a.option } else { return nil } }
    private func next(_ k: Int) -> Int { (k + 1) % c.options.count }

    /// Пункты меню серые, когда у них нет действия.
    func draw() {
        for (i, place) in c.places.enumerated() {
            let head = "\(c.title), \(place.title): "
            items[i].toolTip = nil
            items[i].action = nil
            switch states[i] {
            case .asking: items[i].title = head + "проверяется…"
            case .changing: items[i].title = head + "переключается…"
            case .away: items[i].title = head + (place.ssh == nil ? "не удалось прочитать" : "нет связи")
            case .known(let a):
                let o = c.options[a.option]
                items[i].title = (o.icon.isEmpty ? "" : o.icon + " ") + head + o.title
                items[i].toolTip = "Нажми, чтобы переключить: \(c.options[next(a.option)].title)"
                items[i].action = #selector(toggle(_:))
            }
        }
        let here = option(0)
        let ready = c.places.indices.allSatisfy { option($0) != nil }
        allItem.title = (c.places.count == 2 ? "Переключить оба: " : "Переключить все: ") + (here.map { c.options[next($0)].title } ?? "…")
        allItem.action = ready ? #selector(toggleAll(_:)) : nil
        let parts = c.places.enumerated().map { i, place -> String in
            guard case .known(let a) = states[i], let up = a.service else { return "\(place.title) — неизвестно" }
            return "\(place.title) — " + (up ? "работает" : "не запущен ⚠️")
        }
        serviceItem.title = "\(c.service ?? "Служба"): " + parts.joined(separator: ", ")
        onChange()
    }

    func refresh() {
        for i in c.places.indices where states[i] != .changing && !asking.contains(i) {
            asking.insert(i)
            queues[i].async { [weak self, c] in
                let answer = c.ask(c.places[i])
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asking.remove(i)
                    // пока спрашивали, могли нажать кнопку: её ответ новее
                    if self.states[i] == .changing { return }
                    self.states[i] = answer.map(State.known) ?? .away
                    self.draw()
                }
            }
        }
    }

    func set(_ i: Int, to k: Int) {
        guard states[i] != .changing else { return }
        states[i] = .changing
        draw()
        queues[i].async { [weak self, c] in
            let answer = c.ask(c.places[i], set: c.options[k].value)
            DispatchQueue.main.async {
                guard let self else { return }
                self.states[i] = answer.map(State.known) ?? .away
                self.draw()
                if answer?.option != k {
                    let a = NSAlert()
                    a.alertStyle = .warning
                    a.messageText = "\(c.places[i].title): не переключилось"
                    a.informativeText = c.places[i].ssh == nil ? "Не удалось записать \(c.file)" : "Нет связи или нет прав на запись. Режим там прежний."
                    NSApp.activate(ignoringOtherApps: true)
                    a.runModal()
                }
            }
        }
    }

    @objc func toggle(_ sender: NSMenuItem) {
        if let k = option(sender.tag) { set(sender.tag, to: next(k)) }
    }

    @objc func toggleAll(_ sender: NSMenuItem) {
        guard let here = option(0) else { return }
        for i in c.places.indices { set(i, to: next(here)) }
    }
}

/// VPNDispatcher --test: проверка переключателей во временной папке, без окна и без сети.
func testSwitches() -> Bool {
    var good = true
    func check(_ name: String, _ ok: Bool) { print(ok ? "верно  " : "ОШИБКА ", name); if !ok { good = false } }
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("vpn-dispatcher-test-\(getpid())").path
    defer { try? fm.removeItem(atPath: home) }
    try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    let dir = home + "/Папка с 'кавычкой'", file = dir + "/mode"
    let o: [String: Any] = ["title": "Режим", "file": "~/Папка с 'кавычкой'/mode", "port": 1,
                            "options": [["value": "a", "title": "первый", "icon": "1"], ["value": "b", "title": "второй", "icon": "2"]],
                            "places": [["title": "Здесь"], ["title": "Там", "ssh": "example.invalid"]]]
    guard let c = SwitchConfig(o) else { print("ОШИБКА  настройки не разобраны"); return false }
    let here = c.places[0]
    func text() -> String? { try? String(contentsOfFile: file, encoding: .utf8) }
    func ask(_ v: String? = nil) -> SwitchConfig.Answer? { c.ask(here, set: v, home: home) }
    check("файла нет — первый вариант, файл не создан", ask()?.option == 0 && text() == nil)
    check("запись второго варианта", ask("b")?.option == 1 && text() == "b")
    check("права 0600", (try? fm.attributesOfItem(atPath: file)[.posixPermissions] as? Int) == 0o600)
    check("обратно, без черновиков", ask("a")?.option == 0 && (try? fm.contentsOfDirectory(atPath: dir)) == ["mode"])
    try? "b\n".write(toFile: file, atomically: false, encoding: .utf8)
    check("лишний перевод строки не мешает", ask()?.option == 1)
    try? "чепуха".write(toFile: file, atomically: false, encoding: .utf8)
    check("незнакомое слово — первый вариант", ask()?.option == 0)
    chmod(dir, 0o500)
    check("нет прав — ошибка, файл прежний", ask("b") == nil && text() == "чепуха")
    chmod(dir, 0o700)
    check("закрытый порт — служба не запущена", ask()?.service == false)
    check("нет связи — нет ответа", c.ask(c.places[1], limit: 8) == nil)
    check("неполные настройки не принимаются", SwitchConfig(["title": "x", "file": "y"]) == nil)

    let menu = NSMenu(), s = SwitchController(c)
    s.addItems(to: menu)
    check("пока неизвестно — нажать нельзя", menu.items.allSatisfy { $0.action == nil } && s.icon == "")
    s.states = [.known(.init(option: 0, service: true)), .away]
    s.draw()
    check("нет связи со вторым — первый переключается, «оба» нет", menu.items.map { $0.action != nil } == [true, false, false, false] && s.icon == "1")
    s.states = [.known(.init(option: 1, service: true)), .known(.init(option: 0, service: true))]
    s.draw()
    check("режим виден в меню и в строке", menu.items[0].title == "2 Режим, Здесь: второй" && menu.items[2].title == "Переключить оба: первый" && s.icon == "2")
    s.states[0] = .known(.init(option: 1, service: false))
    s.draw()
    check("служба упала — предупреждение", s.icon == "⚠️" && menu.items[3].title.contains("Здесь — не запущен"))

    // нажатие пункта целиком: запрос состояния ещё идёт, а человек уже нажал
    setenv("HOME", home, 1)
    var one = o
    one["places"] = nil
    let menu1 = NSMenu(), s1 = SwitchController(SwitchConfig(one)!)
    s1.addItems(to: menu1)
    func wait(_ ready: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return ready()
    }
    func shows(_ k: Int) -> Bool { if case .known(let a) = s1.states[0] { return a.option == k } else { return false } }
    s1.refresh()
    check("состояние прочиталось", wait { shows(0) })
    s1.refresh()
    s1.toggle(menu1.items[0])
    check("нажатие переключает", wait { shows(1) } && text() == "b")
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check("старый ответ не вернул прежний режим", shows(1))
    s1.toggle(menu1.items[0])
    check("второе нажатие возвращает", wait { shows(0) } && text() == "a")
    return good
}

if CommandLine.arguments.contains("--test") { exit(testSwitches() ? 0 : 1) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
if CommandLine.arguments.contains("--print-menu") {
    // показать, что в меню, и выйти: для проверки без снимков экрана
    DispatchQueue.main.asyncAfter(deadline: .now() + 9) {
        print("строка меню:", delegate.statusItem.button?.title ?? "нет", "| окно значка:", delegate.statusItem.button?.window != nil)
        for i in delegate.statusItem.menu?.items ?? [] { print(i.isSeparatorItem ? "———" : (i.action == nil ? "  " : "▸ ") + i.title) }
        exit(0)
    }
}
app.run()
