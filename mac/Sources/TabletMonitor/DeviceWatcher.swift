import Foundation

/// Fica de olho no `adb devices`. Quando um tablet aparece: instala o app (se faltar),
/// cria o túnel `adb reverse`, acorda a tela e abre o app.
final class DeviceWatcher {
    static let packageName = "dev.tabletmonitor"

    var onDevicesChanged: (([String]) -> Void)?

    private let adbPath: String
    private let apkPath: String?
    private let port: UInt16
    private let queue = DispatchQueue(label: "tabletmonitor.adb")
    private var known: Set<String> = []
    private var timer: DispatchSourceTimer?

    init(adbPath: String, apkPath: String?, port: UInt16) {
        self.adbPath = adbPath
        self.apkPath = apkPath
        self.port = port
    }

    static func findADB() -> String? {
        var candidates: [String] = []
        if let bundled = Bundle.main.path(forResource: "adb", ofType: nil) { candidates.append(bundled) }
        if let home = ProcessInfo.processInfo.environment["ANDROID_HOME"] { candidates.append("\(home)/platform-tools/adb") }
        candidates += [
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 2.0)
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    /// Reinstala o APK e reabre o app em todos os tablets conectados.
    func reinstallAll() {
        queue.async { for serial in self.known { self.setUp(serial, forceInstall: true) } }
    }

    private func poll() {
        // Garante o servidor do adb rodando antes, com a saída descartada.
        run(["start-server"], timeout: 15)
        guard let output = run(["devices"], timeout: 10) else { return }
        var ready = Set<String>()
        for line in output.split(separator: "\n").dropFirst() {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count >= 2 && parts[1] == "device" { ready.insert(String(parts[0])) }
        }
        let added = ready.subtracting(known)
        let changed = ready != known
        known = ready
        for serial in added.sorted() { setUp(serial, forceInstall: false) }
        if changed {
            let list = ready.sorted()
            DispatchQueue.main.async { self.onDevicesChanged?(list) }
        }
    }

    private func setUp(_ serial: String, forceInstall: Bool) {
        NSLog("TabletMonitor: preparando tablet \(serial)")
        let installed = run(["-s", serial, "shell", "pm", "path", Self.packageName], timeout: 15)?.contains("package:") ?? false
        if (forceInstall || !installed), let apkPath {
            NSLog("TabletMonitor: instalando APK no tablet")
            run(["-s", serial, "install", "-r", apkPath], timeout: 120)
        }
        run(["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"], timeout: 10)
        run(["-s", serial, "shell", "input", "keyevent", "KEYCODE_WAKEUP"], timeout: 10)
        run(["-s", serial, "shell", "am", "start", "-n", "\(Self.packageName)/.MainActivity"], timeout: 15)
    }

    /// Roda o adb com a saída num arquivo temporário (um pipe poderia travar se o
    /// adb iniciar o servidor em segundo plano e ele herdar o pipe).
    @discardableResult
    private func run(_ args: [String], timeout: TimeInterval) -> String? {
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("tabletmonitor-adb-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: outURL) else { return nil }
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: outURL)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = args
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            NSLog("TabletMonitor: adb \(args.joined(separator: " ")) demorou demais")
            return nil
        }
        return (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
    }
}
