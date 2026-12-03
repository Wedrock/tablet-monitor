import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// Captura um monitor (o virtual do tablet ou o principal) com ScreenCaptureKit e codifica em H.264 (VideoToolbox).
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    var onConfig: ((Int, Int, Data, Data) -> Void)?
    /// (dados Annex B, keyframe, pts em µs, quadro de empurrão)
    var onFrame: ((Data, Bool, Int64, Bool) -> Void)?
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "tabletmonitor.capture")
    /// Fila só para empacotar e enviar: o quadro sai assim que o encoder entrega, sem
    /// esperar atrás das chamadas de captura/codificação na fila `queue`.
    private let emitQueue = DispatchQueue(label: "tabletmonitor.emit", qos: .userInteractive)
    private let genLock = NSLock()
    private var emitGeneration = 0
    private var stream: SCStream?
    private var session: VTCompressionSession?
    private var generation = 0
    private var forceKeyframe = true
    private var lastParameterSets: Data?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.zero
    private var flushToken = 0
    // Controle de bitrate por realimentação (na emitQueue): o encoder Intel ignora
    // DataRateLimits com texto rolando e chega a ~40 Mbps.
    private static let baseBitrate = 20_000_000
    private static let peakBitrate = 25_000_000
    private var rateTarget = ScreenStreamer.baseBitrate
    private var rateBytes = 0
    private var rateWindowStart: Int64 = 0

    // MARK: - Controle

    /// `displayID`: monitor a capturar (nil = o principal).
    func start(displayID: CGDirectDisplayID?, maxWidth: Int, maxHeight: Int) {
        queue.async {
            self.teardown()
            self.generation += 1
            self.publishGeneration()
            self.lookUp(displayID: displayID, maxWidth: maxWidth, maxHeight: maxHeight, gen: self.generation, attempt: 0)
        }
    }

    /// Um monitor virtual recém-criado demora um pouco para aparecer no ScreenCaptureKit.
    private func lookUp(displayID: CGDirectDisplayID?, maxWidth: Int, maxHeight: Int, gen: Int, attempt: Int) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            self.queue.async {
                guard gen == self.generation else { return }
                guard let content else {
                    self.onError?("Sem permissão de Gravação de Tela (\(error?.localizedDescription ?? "?"))")
                    return
                }
                let wanted = displayID ?? CGMainDisplayID()
                if let display = content.displays.first(where: { $0.displayID == wanted }) {
                    self.begin(display: display, maxWidth: maxWidth, maxHeight: maxHeight)
                } else if attempt < 20 {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                        guard gen == self.generation else { return }
                        self.lookUp(displayID: displayID, maxWidth: maxWidth, maxHeight: maxHeight, gen: gen, attempt: attempt + 1)
                    }
                } else if let display = content.displays.first {
                    self.onError?("Monitor do tablet não apareceu na captura; espelhando o principal")
                    self.begin(display: display, maxWidth: maxWidth, maxHeight: maxHeight)
                } else {
                    self.onError?("Nenhuma tela encontrada")
                }
            }
        }
    }

    func stop() {
        queue.async {
            self.generation += 1
            self.publishGeneration()
            self.teardown()
        }
    }

    func requestKeyframe() {
        queue.async {
            self.forceKeyframe = true
            // Se a tela estiver parada, não chega quadro novo: recodifica o último.
            if let pb = self.lastPixelBuffer {
                self.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            }
        }
    }

    // MARK: - Captura

    /// Cria o encoder, tentando algumas vezes: logo após o app reabrir, o encoder de
    /// hardware pode ainda estar preso à sessão anterior.
    private func prepareEncoder(width: Int, height: Int) -> Bool {
        var ready = makeEncoder(width: width, height: height)
        for _ in 0..<5 where !ready {
            Thread.sleep(forTimeInterval: 0.2)
            ready = makeEncoder(width: width, height: height)
        }
        if !ready { onError?("Falha ao criar o codificador H.264") }
        return ready
    }

    private func begin(display: SCDisplay, maxWidth: Int, maxHeight: Int) {
        var srcW = display.width, srcH = display.height
        if let mode = CGDisplayCopyDisplayMode(display.displayID) {
            srcW = mode.pixelWidth
            srcH = mode.pixelHeight
        }
        let (w, h) = Self.fit(srcW: srcW, srcH: srcH, maxW: maxWidth, maxH: maxHeight)

        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.showsCursor = true
        config.scalesToFit = true
        config.queueDepth = 3 // fila curta: quadro velho não fica esperando

        guard prepareEncoder(width: w, height: h) else { return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            onError?("Falha na captura: \(error.localizedDescription)")
            return
        }
        self.stream = stream
        forceKeyframe = true
        emitQueue.sync { lastParameterSets = nil }
        NSLog("TabletMonitor: capturando \(srcW)x\(srcH) -> \(w)x\(h)")
        stream.startCapture { [weak self] error in
            if let error { self?.onError?("Falha ao iniciar captura: \(error.localizedDescription)") }
        }
    }

    private func teardown() {
        stream?.stopCapture { _ in }
        stream = nil
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        lastPixelBuffer = nil
    }

    static func fit(srcW: Int, srcH: Int, maxW: Int, maxH: Int) -> (Int, Int) {
        var scale = 1.0
        if maxW > 0 && maxH > 0 {
            scale = min(1.0, Double(maxW) / Double(srcW), Double(maxH) / Double(srcH))
        }
        let w = max(2, Int(Double(srcW) * scale) & ~1)
        let h = max(2, Int(Double(srcH) * scale) & ~1)
        return (w, h)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        lastPixelBuffer = pixelBuffer
        let capPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        Stats.shared.captured(latencyMs: Double(hostMicros() - Int64(CMTimeGetSeconds(capPTS) * 1_000_000)) / 1000)
        encode(pixelBuffer, pts: capPTS)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("Captura parou: \(error.localizedDescription)")
    }

    // MARK: - Codificação

    /// Ajustes (para testes): `defaults write dev.tabletmonitor.mac TMMaxFrameDelay -int N`
    /// e `TMLowLatencyRC -bool YES`. Padrão: atraso 0, controle de taxa normal.
    private func makeEncoder(width: Int, height: Int) -> Bool {
        let defaults = UserDefaults.standard
        let maxFrameDelay = defaults.object(forKey: "TMMaxFrameDelay") as? Int ?? 0
        // O controle de taxa de baixa latência trava o encoder Intel (Skylake) sob carga:
        // quadros com ~1 s de atraso. Fica desligado, a não ser que se peça.
        let wantLowLatency = defaults.object(forKey: "TMLowLatencyRC") as? Bool ?? false

        func create(lowLatency: Bool) -> VTCompressionSession? {
            var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
            return status == noErr ? created : nil
        }
        var lowLatency = wantLowLatency
        var made = create(lowLatency: lowLatency)
        if made == nil && lowLatency { lowLatency = false; made = create(lowLatency: false) }
        guard let s = made else { return false }

        // 20 Mbps de média, teto de 25 Mbps: folga para texto nítido sem estourar o USB.
        let bitrate = Self.baseBitrate
        let peak = Self.peakBitrate
        var failed: [String] = []
        func set(_ key: CFString, _ value: CFTypeRef) {
            if VTSessionSetProperty(s, key: key, value: value) != noErr { failed.append(key as String) }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse) // sem B-frames
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, maxFrameDelay as CFNumber)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        // Teto em duas janelas (1 s e 100 ms); só a de 1 s o encoder Intel ignorava.
        set(kVTCompressionPropertyKey_DataRateLimits, [peak / 8, 1, peak / 8 / 10, 0.1] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 5 as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
        NSLog("TabletMonitor: encoder %dx%d lowLatencyRC=%@ maxFrameDelay=%d bitrate=%d falhas=%@",
              width, height, lowLatency ? "sim" : "não", maxFrameDelay, bitrate, failed.joined(separator: ","))
        session = s
        emitQueue.sync { rateTarget = bitrate; rateBytes = 0; rateWindowStart = hostMicros() }
        return true
    }

    /// A cada 0,5 s compara a taxa real com o teto e ajusta o AverageBitRate.
    private func regulateBitrate(adding bytes: Int) {
        rateBytes += bytes
        let now = hostMicros()
        let elapsed = now - rateWindowStart
        guard elapsed >= 500_000, let session else { return }
        let rate = Double(rateBytes) * 8 / (Double(elapsed) / 1e6)
        rateBytes = 0
        rateWindowStart = now
        var target = rateTarget
        if rate > Double(Self.peakBitrate) {
            target = max(4_000_000, Int(Double(rateTarget) * 22_000_000 / rate))
        } else if rate < 18_000_000 && rateTarget < Self.baseBitrate {
            target = min(Self.baseBitrate, Int(Double(rateTarget) * 1.15))
        }
        if abs(target - rateTarget) > rateTarget / 20 {
            rateTarget = target
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: target as CFNumber)
        }
    }

    /// `push`: reenvio do último quadro só para empurrar o anterior para fora do encoder.
    private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, push: Bool = false) {
        guard let session else { return }
        let pts = CMTimeCompare(pts, lastPTS) > 0 ? pts : CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000))
        lastPTS = pts
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframe = false
        }
        let gen = generation
        let submitted = hostMicros()
        VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            if !push { Stats.shared.encoded(latencyMs: Double(hostMicros() - submitted) / 1000) }
            self.emitQueue.async {
                guard gen == self.currentGeneration() else { return }
                self.emit(sample, push: push)
            }
        }
        // O encoder Intel segura o último quadro até chegar o próximo, mesmo com
        // MaxFrameDelayCount = 0. Se a tela parar (nenhum quadro novo em 30 ms, quase 2 quadros a 60 fps), reenvia
        // o mesmo quadro: sai um P-frame quase vazio e o quadro real é entregue na hora.
        // (VTCompressionSessionCompleteFrames também resolve, mas transforma o quadro
        // seguinte em keyframe.) Sob carga o próximo quadro chega antes e nada muda.
        flushToken &+= 1
        guard !push else { return }
        let token = flushToken
        queue.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
            guard let self, token == self.flushToken, let pb = self.lastPixelBuffer else { return }
            self.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()), push: true)
        }
    }

    private func publishGeneration() { genLock.lock(); emitGeneration = generation; genLock.unlock() }
    private func currentGeneration() -> Int { genLock.lock(); defer { genLock.unlock() }; return emitGeneration }

    /// Roda na `emitQueue` (é a única que mexe em `lastParameterSets` fora do início da captura).
    private func emit(_ sample: CMSampleBuffer, push: Bool) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let keyFrame = !notSync

        if keyFrame, let format = CMSampleBufferGetFormatDescription(sample),
           let sps = Self.parameterSet(format, 0), let pps = Self.parameterSet(format, 1) {
            let combined = sps + pps
            if combined != lastParameterSets {
                lastParameterSets = combined
                let dims = CMVideoFormatDescriptionGetDimensions(format)
                onConfig?(Int(dims.width), Int(dims.height), sps, pps)
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copied == noErr else { return }

        // AVCC (prefixo de 4 bytes com tamanho) -> Annex B (00 00 00 01)
        data.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            var offset = 0
            while offset + 4 <= length {
                let nalLength = Int(p[offset]) << 24 | Int(p[offset + 1]) << 16 | Int(p[offset + 2]) << 8 | Int(p[offset + 3])
                p[offset] = 0; p[offset + 1] = 0; p[offset + 2] = 0; p[offset + 3] = 1
                offset += 4 + nalLength
            }
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let micros = Int64(CMTimeGetSeconds(pts) * 1_000_000)
        regulateBitrate(adding: data.count)
        onFrame?(data, keyFrame, micros, push)
    }

    private static func parameterSet(_ format: CMFormatDescription, _ index: Int) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard status == noErr, let pointer else { return nil }
        return Data(bytes: pointer, count: size)
    }
}
