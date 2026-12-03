import AppKit
import CoreGraphics
import IOKit.pwr_mgt

/// Como o tablet aparece para o Mac.
enum TabletRole: String, CaseIterable {
    case main      // monitor próprio e principal (barra de menus e Dock no tablet)
    case extended  // monitor próprio, ao lado do Mac
    case mirror    // cópia da tela principal (comportamento antigo)

    var title: String {
        switch self {
        case .main: return "Monitor principal"
        case .extended: return "Monitor estendido"
        case .mirror: return "Espelhar a tela do Mac"
        }
    }

    static var saved: TabletRole {
        get { TabletRole(rawValue: UserDefaults.standard.string(forKey: "TMRole") ?? "") ?? .main }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "TMRole") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let port: UInt16 = 7070

    private let server = StreamServer()
    private let streamer = ScreenStreamer()
    private let injector = InputInjector()
    private let virtualDisplay = VirtualDisplay()
    /// Resolução do tablet (pixels), vinda do hello. Só usada na thread principal.
    private var tabletSize: (Int, Int)?
    /// Tamanho em pixels que o streamer está capturando do monitor virtual.
    private var capturedPixels: (Int, Int)?
    private var removalWork: DispatchWorkItem?
    private var watcher: DeviceWatcher?
    private var statusItem: NSStatusItem!

    private var devices: [String] = []
    private var streaming = false
    private var lastError: String?
    private var sleepAssertion: IOPMAssertionID = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "Tablet Monitor") {
            image.isTemplate = true
            statusItem.button?.image = image
        } else {
            statusItem.button?.title = "TM"
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        // Pede as duas permissões logo na primeira execução.
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        _ = InputInjector.isTrusted(prompt: true)

        wire()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        do {
            try server.start(port: Self.port)
        } catch {
            lastError = "Porta \(Self.port) indisponível: \(error.localizedDescription)"
        }

        if let adb = DeviceWatcher.findADB() {
            let apk = Bundle.main.path(forResource: "TabletMonitor", ofType: "apk")
            let watcher = DeviceWatcher(adbPath: adb, apkPath: apk, port: Self.port)
            watcher.onDevicesChanged = { [weak self] list in self?.devices = list }
            watcher.start()
            self.watcher = watcher
        } else {
            lastError = "adb não encontrado"
        }
    }

    private func wire() {
        server.onHello = { [weak self] w, h in
            guard let self else { return }
            NSLog("TabletMonitor: tablet conectado (\(w)x\(h))")
            DispatchQueue.main.async {
                self.tabletSize = (w, h)
                self.removalWork?.cancel()
                self.removalWork = nil
                self.attach()
                self.setStreaming(true)
            }
        }
        server.onDisconnect = { [weak self] in
            guard let self else { return }
            NSLog("TabletMonitor: tablet desconectado")
            self.streamer.stop()
            DispatchQueue.main.async {
                self.setStreaming(false)
                self.capturedPixels = nil
                // O app do tablet reconecta sozinho em ~1 s. Só remove o monitor se ele
                // não voltar, para as janelas não ficarem pulando de tela à toa.
                self.removalWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.streaming else { return }
                    self.injector.displayID = nil
                    self.virtualDisplay.destroy()
                    self.tabletSize = nil
                }
                self.removalWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
            }
        }
        server.onPointer = { [weak self] type, a, b in self?.injector.handle(type: type, a: a, b: b) }
        server.onKeyframeRequest = { [weak self] in self?.streamer.requestKeyframe() }
        streamer.onConfig = { [weak self] w, h, sps, pps in self?.server.sendConfig(width: w, height: h, sps: sps, pps: pps) }
        streamer.onFrame = { [weak self] data, key, pts, push in self?.server.sendFrame(data, keyFrame: key, ptsMicros: pts, filler: push) }
        streamer.onError = { [weak self] message in
            NSLog("TabletMonitor: \(message)")
            DispatchQueue.main.async { self?.lastError = message }
        }
    }

    /// Liga o tablet de acordo com o papel escolhido no menu. Thread principal.
    private func attach() {
        guard let (w, h) = tabletSize else { return }
        let role = TabletRole.saved
        guard role != .mirror, let id = virtualDisplay.create(pixelWidth: w, pixelHeight: h) else {
            if role != .mirror { lastError = "Monitor virtual indisponível; espelhando" }
            virtualDisplay.destroy()
            injector.displayID = nil
            capturedPixels = nil
            streamer.start(displayID: nil, maxWidth: w, maxHeight: h)
            return
        }
        injector.displayID = id
        arrangeUntil = Date().addingTimeInterval(8)
        arrange(id, attempt: 0)
        capturedPixels = Self.pixelSize(id)
        streamer.start(displayID: id, maxWidth: w, maxHeight: h)
    }

    /// Logo depois de criado, o monitor ainda não tem posição definida, e o macOS ainda
    /// reaplica o último arranjo que lembra (às vezes espelhado) um pouco depois. Durante
    /// os primeiros segundos, confere e corrige; depois disso, quem manda é o usuário
    /// (Ajustes → Monitores).
    private var arrangeUntil = Date.distantPast

    private func arrange(_ id: CGDirectDisplayID, attempt: Int) {
        guard virtualDisplay.displayID == id, Date() < arrangeUntil else { return }
        enforceRole(id)
        guard attempt < 20 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            self?.arrange(id, attempt: attempt + 1)
        }
    }

    private func enforceRole(_ id: CGDirectDisplayID) {
        switch TabletRole.saved {
        case .main: if VirtualDisplay.needsArranging(main: id) { VirtualDisplay.makeMain(id) }
        case .extended: virtualDisplay.giveBackMain()
        case .mirror: break
        }
    }

    private static func pixelSize(_ id: CGDirectDisplayID) -> (Int, Int)? {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        return (mode.pixelWidth, mode.pixelHeight)
    }

    /// Resolução trocada em Ajustes → Monitores: guarda a escolha e reinicia a captura
    /// no tamanho novo (o tablet recria o decodificador ao receber a nova configuração).
    @objc private func screensChanged() {
        guard streaming, let id = virtualDisplay.displayID, let (w, h) = tabletSize else { return }
        if Date() < arrangeUntil { enforceRole(id) }
        virtualDisplay.rememberCurrentMode()
        guard let now = Self.pixelSize(id), let before = capturedPixels, now != before else { return }
        NSLog("TabletMonitor: resolução do monitor virtual mudou para \(now.0)x\(now.1)")
        capturedPixels = now
        streamer.start(displayID: id, maxWidth: w, maxHeight: h)
    }

    func applicationWillTerminate(_ notification: Notification) {
        virtualDisplay.giveBackMain()
        virtualDisplay.destroy()
    }

    /// Enquanto espelha, não deixa a tela do Mac apagar (senão o tablet congela).
    private func setStreaming(_ on: Bool) {
        streaming = on
        if on {
            lastError = nil
            if sleepAssertion == 0 {
                IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                            IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "Tablet Monitor espelhando a tela" as CFString, &sleepAssertion)
            }
        } else if sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        let role = TabletRole.saved
        info(streaming ? (virtualDisplay.displayID != nil ? "Tablet ativo: \(role.title.lowercased())" : "Espelhando no tablet") : (devices.isEmpty ? "Nenhum tablet conectado" : "Tablet conectado, aguardando o app"))
        if let lastError { info("⚠️ \(lastError)") }
        menu.addItem(.separator())
        info("Usar o tablet como:")
        for option in TabletRole.allCases {
            let item = menu.addItem(withTitle: option.title, action: #selector(chooseRole(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.rawValue
            item.state = option == role ? .on : .off
            item.indentationLevel = 1
        }
        menu.addItem(withTitle: "Ajustes de Monitores (resolução e posição)…", action: #selector(openDisplays), keyEquivalent: "").target = self
        menu.addItem(.separator())
        info("Gravação de Tela: \(CGPreflightScreenCaptureAccess() ? "OK" : "FALTA")")
        info("Acessibilidade (toque): \(InputInjector.isTrusted(prompt: false) ? "OK" : "FALTA")")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Abrir Ajustes de Privacidade…", action: #selector(openPrivacy), keyEquivalent: "").target = self
        let reinstall = menu.addItem(withTitle: "Reinstalar app no tablet", action: #selector(reinstall), keyEquivalent: "")
        reinstall.target = self
        reinstall.isEnabled = watcher != nil && !devices.isEmpty
        menu.addItem(.separator())
        menu.addItem(withTitle: "Sair do Tablet Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func chooseRole(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let role = TabletRole(rawValue: raw) else { return }
        TabletRole.saved = role
        lastError = nil
        if role == .mirror {
            virtualDisplay.giveBackMain()
        }
        if streaming { attach() }
    }

    @objc private func openDisplays() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
    }

    @objc private func reinstall() { watcher?.reinstallAll() }

    @objc private func openPrivacy() {
        let url = CGPreflightScreenCaptureAccess()
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        NSWorkspace.shared.open(URL(string: url)!)
    }
}
