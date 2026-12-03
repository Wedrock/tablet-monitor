import AppKit
import CoreGraphics

/// Monitor virtual do macOS (CGVirtualDisplay). Para o sistema é um monitor como outro
/// qualquer: aparece em Ajustes → Monitores, pode ser o principal (barra de menus e Dock),
/// tem resolução própria e as janelas são arrastadas para ele. O app só captura a imagem
/// dele e manda para o tablet. Tudo aqui roda na thread principal.
final class VirtualDisplay {
    private var display: CGVirtualDisplay?
    private(set) var pixelWidth = 0
    private(set) var pixelHeight = 0

    var displayID: CGDirectDisplayID? { display?.displayID }

    /// Cria o monitor com a resolução nativa do tablet (em pixels). Se já existir com o
    /// mesmo tamanho, reaproveita.
    func create(pixelWidth: Int, pixelHeight: Int) -> CGDirectDisplayID? {
        if let display, self.pixelWidth == pixelWidth, self.pixelHeight == pixelHeight {
            return display.displayID
        }
        destroy()

        // Modos em pontos. Com hiDPI o macOS oferece cada um em Retina (2x) também,
        // igual a um monitor físico. O padrão é a metade da tela do tablet: 1 ponto =
        // 2x2 pixels do tablet, imagem 1:1 sem reescala.
        let halfW = pixelWidth / 2, halfH = pixelHeight / 2
        var sizes: [(Int, Int)] = []
        for factor in [1.0, 1.125, 1.25, 1.3125, 1.5, 2.0] {
            let w = Int((Double(halfW) * factor).rounded()) & ~1
            let h = Int((Double(halfH) * factor).rounded()) & ~1
            if !sizes.contains(where: { $0 == (w, h) }) { sizes.append((w, h)) }
        }
        let largest = sizes.map { $0.0 }.max() ?? pixelWidth

        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue.main
        descriptor.name = "Tablet Monitor"
        descriptor.maxPixelsWide = UInt32(largest * 2)
        descriptor.maxPixelsHigh = UInt32(largest * 2 * pixelHeight / max(pixelWidth, 1))
        descriptor.sizeInMillimeters = Self.physicalSize(pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        // Identificadores fixos: o macOS lembra a posição, a resolução e se é o
        // monitor principal de uma conexão para a outra.
        descriptor.vendorID = 0x7454
        descriptor.productID = 0x4D4E
        descriptor.serialNum = UInt32(truncatingIfNeeded: pixelWidth << 16 | pixelHeight)
        // Primárias sRGB / D65.
        descriptor.redPrimary = CGPoint(x: 0.640, y: 0.330)
        descriptor.greenPrimary = CGPoint(x: 0.300, y: 0.600)
        descriptor.bluePrimary = CGPoint(x: 0.150, y: 0.060)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        descriptor.terminationHandler = { _, _ in NSLog("TabletMonitor: monitor virtual encerrado pelo sistema") }

        guard let made = CGVirtualDisplay(descriptor: descriptor) else {
            NSLog("TabletMonitor: não foi possível criar o monitor virtual")
            return nil
        }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        settings.modes = sizes.map { CGVirtualDisplayMode(width: UInt($0.0), height: UInt($0.1), refreshRate: 60) }
            + [CGVirtualDisplayMode(width: UInt(pixelWidth), height: UInt(pixelHeight), refreshRate: 60)]
        guard made.apply(settings) else {
            NSLog("TabletMonitor: o macOS recusou os modos do monitor virtual")
            return nil
        }
        display = made
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        restoreMode()
        NSLog("TabletMonitor: monitor virtual \(made.displayID) criado (\(pixelWidth)x\(pixelHeight) px)")
        return made.displayID
    }

    func destroy() {
        guard let display else { return }
        NSLog("TabletMonitor: removendo monitor virtual \(display.displayID)")
        self.display = nil // soltar o objeto desliga o monitor; as janelas voltam para o Mac
        pixelWidth = 0
        pixelHeight = 0
    }

    /// Tamanho físico aproximado, para o macOS escolher a escala certa (Tab S8: 11").
    private static func physicalSize(pixelWidth: Int, pixelHeight: Int) -> CGSize {
        let ppi = 274.0
        return CGSize(width: Double(pixelWidth) / ppi * 25.4, height: Double(pixelHeight) / ppi * 25.4)
    }

    // MARK: - Resolução

    private var modeKey: String { "TMVirtualMode-\(pixelWidth)x\(pixelHeight)" }

    /// Guarda a resolução escolhida em Ajustes → Monitores, para usar na próxima conexão.
    func rememberCurrentMode() {
        guard let id = displayID, let mode = CGDisplayCopyDisplayMode(id) else { return }
        UserDefaults.standard.set([mode.width, mode.height, mode.pixelWidth], forKey: modeKey)
    }

    private func restoreMode() {
        guard let id = displayID else { return }
        let saved = UserDefaults.standard.array(forKey: modeKey) as? [Int]
        let want = saved ?? [pixelWidth / 2, pixelHeight / 2, pixelWidth] // padrão: Retina 1:1
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
        guard want.count == 3,
              let mode = modes.first(where: { $0.width == want[0] && $0.height == want[1] && $0.pixelWidth == want[2] })
        else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    // MARK: - Monitor principal

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Verdadeiro se `id` não é o principal ou se algum monitor espelha ele (ou vice-versa).
    static func needsArranging(main id: CGDirectDisplayID) -> Bool {
        CGMainDisplayID() != id || onlineDisplays().contains { other in
            other != id && (CGDisplayMirrorsDisplay(other) == id || CGDisplayMirrorsDisplay(id) == other)
        }
    }

    /// O monitor principal é o que está na origem (0,0). Põe `target` lá, mantém os
    /// outros onde estavam em relação a ele e desfaz qualquer espelhamento entre eles
    /// (monitores sobrepostos viram espelho no macOS, então ninguém pode ficar por cima).
    static func makeMain(_ target: CGDirectDisplayID) {
        guard needsArranging(main: target) else { return }
        let ids = onlineDisplays()
        let t = CGDisplayBounds(target)
        let targetRect = CGRect(origin: .zero, size: t.size)

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        if CGDisplayMirrorsDisplay(target) != kCGNullDirectDisplay {
            CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay)
        }
        CGConfigureDisplayOrigin(config, target, 0, 0)
        var leftEdge: CGFloat = 0
        for id in ids where id != target {
            let mirrored = CGDisplayMirrorsDisplay(id)
            if mirrored == target || CGDisplayMirrorsDisplay(target) == id {
                CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            } else if mirrored != kCGNullDirectDisplay {
                continue // espelho de um terceiro monitor: deixa como está
            }
            let b = CGDisplayBounds(id)
            var r = b.offsetBy(dx: -t.minX, dy: -t.minY)
            if r.intersects(targetRect) {
                r.origin = CGPoint(x: leftEdge - b.width, y: 0)
                leftEdge -= b.width
            } else {
                leftEdge = min(leftEdge, r.minX)
            }
            CGConfigureDisplayOrigin(config, id, Int32(r.minX), Int32(r.minY))
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        NSLog("TabletMonitor: monitor \(target) como principal: \(result == .success ? "ok" : "erro \(result.rawValue)")")
    }

    /// Modo estendido: o monitor do Mac volta a ser o principal e nada fica espelhado.
    func giveBackMain() {
        guard let id = displayID else { return }
        let ids = Self.onlineDisplays().filter { $0 != id }
        guard let other = ids.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? ids.first else { return }
        let mirrored = CGDisplayMirrorsDisplay(other) == id || CGDisplayMirrorsDisplay(id) == other
        if CGMainDisplayID() == id || mirrored { Self.makeMain(other) }
    }
}
