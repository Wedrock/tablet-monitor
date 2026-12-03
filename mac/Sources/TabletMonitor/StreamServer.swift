import Foundation
import Network

/// Servidor TCP só em loopback. O tablet chega aqui pelo túnel `adb reverse`.
/// Um cliente por vez; uma conexão nova substitui a anterior.
final class StreamServer {
    var onHello: ((Int, Int) -> Void)?
    var onDisconnect: (() -> Void)?
    var onPointer: ((UInt8, Float, Float) -> Void)?
    var onKeyframeRequest: (() -> Void)?

    private let queue = DispatchQueue(label: "tabletmonitor.server")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var inFlight = 0
    private var waitingForKeyframe = true
    /// Horário de cada quadro entregue ao socket e ainda não processado.
    private var pendingSince: [Int64] = []
    /// Só considera a conexão congestionada se o quadro mais antigo pendente tem mais
    /// que isso. Contar quadros dava falso positivo com rajadas (e disparava keyframes).
    private let congestionMicros: Int64 = 120_000

    func start(port: UInt16) throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                NSLog("TabletMonitor: listener falhou: \(error). Tentando de novo em 3s.")
                listener.cancel()
                self?.queue.asyncAfter(deadline: .now() + 3) { try? self?.start(port: port) }
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    // MARK: - Conexão

    private func accept(_ conn: NWConnection) {
        if let old = connection {
            connection = nil
            old.cancel()
            onDisconnect?()
        }
        connection = conn
        inFlight = 0
        pendingSince.removeAll()
        waitingForKeyframe = true
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready: self.receive(on: conn)
            case .failed, .cancelled: self.dropped(conn)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func dropped(_ conn: NWConnection) {
        guard connection === conn else { return }
        connection = nil
        onDisconnect?()
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 9, maximumLength: 9) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, data.count == 9 { self.handle([UInt8](data)) }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receive(on: conn)
        }
    }

    private func handle(_ b: [UInt8]) {
        func u32(_ o: Int) -> UInt32 {
            UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
        }
        switch b[0] {
        case 0x01:
            onHello?(Int(Int32(bitPattern: u32(1))), Int(Int32(bitPattern: u32(5))))
        case 0x02:
            onKeyframeRequest?()
        case 0x03:
            // Ping de relógio: devolve o horário do tablet junto com o do Mac.
            guard let conn = connection else { return }
            var payload = Data(b[1..<9])
            payload.appendBE(UInt64(bitPattern: hostMicros()))
            write(conn, type: 0x03, payload: payload, tracked: false)
        case 0x10...0x15:
            onPointer?(b[0], Float(bitPattern: u32(1)), Float(bitPattern: u32(5)))
        default:
            break
        }
    }

    // MARK: - Envio (chamado de qualquer thread)

    func sendConfig(width: Int, height: Int, sps: Data, pps: Data) {
        var payload = Data()
        payload.appendBE(UInt32(width))
        payload.appendBE(UInt32(height))
        payload.appendBE(UInt32(sps.count))
        payload.append(sps)
        payload.append(pps)
        queue.async {
            guard let conn = self.connection else { return }
            self.write(conn, type: 0x01, payload: payload)
        }
    }

    func sendFrame(_ annexB: Data, keyFrame: Bool, ptsMicros: Int64, filler: Bool = false) {
        queue.async {
            guard let conn = self.connection else { return }
            if !keyFrame {
                if self.waitingForKeyframe { return }
                if let oldest = self.pendingSince.first, hostMicros() - oldest > self.congestionMicros {
                    Stats.shared.dropped(inFlight: self.inFlight)
                    // Rede atrasada: descarta e recomeça num keyframe.
                    self.waitingForKeyframe = true
                    self.onKeyframeRequest?()
                    return
                }
            }
            self.waitingForKeyframe = false
            if !filler { Stats.shared.age(ms: Double(hostMicros() - ptsMicros) / 1000) }
            var payload = Data(capacity: annexB.count + 9)
            payload.append((keyFrame ? 1 : 0) | (filler ? 2 : 0)) // bit 1: quadro de empurrão
            payload.appendBE(UInt64(bitPattern: ptsMicros))
            payload.append(annexB)
            self.write(conn, type: 0x02, payload: payload, key: keyFrame)
        }
    }

    private func write(_ conn: NWConnection, type: UInt8, payload: Data, key: Bool = false, tracked: Bool = true) {
        var message = Data(capacity: payload.count + 5)
        message.append(type)
        message.appendBE(UInt32(payload.count))
        message.append(payload)
        guard tracked else {
            conn.send(content: message, completion: .contentProcessed { _ in })
            return
        }
        inFlight += 1
        Stats.shared.inFlight(inFlight)
        let started = hostMicros()
        pendingSince.append(started)
        let size = message.count
        conn.send(content: message, completion: .contentProcessed { [weak self, weak conn] _ in
            guard let self, let conn, conn === self.connection else { return }
            self.inFlight -= 1
            if !self.pendingSince.isEmpty { self.pendingSince.removeFirst() }
            if type == 0x02 { Stats.shared.sent(bytes: size, key: key, latencyMs: Double(hostMicros() - started) / 1000) }
        })
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
