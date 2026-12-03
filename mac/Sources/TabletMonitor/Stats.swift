import CoreMedia
import Foundation

/// Relógio monotônico do Mac em µs (o mesmo dos PTS do ScreenCaptureKit).
func hostMicros() -> Int64 {
    Int64(CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) * 1_000_000)
}

/// Métricas do pipeline, escritas no log a cada 2 s (linha "STATS ...") quando ligadas com
/// `defaults write dev.tabletmonitor.mac TMStats -bool YES` (vale sem reiniciar).
final class Stats {
    static let shared = Stats()

    private let lock = NSLock()
    private var windowStart = hostMicros()
    private var captured = 0, encoded = 0, sent = 0, dropped = 0, bytes = 0, keyframes = 0
    private var capLat: [Double] = [], ageLat: [Double] = [], encLat: [Double] = [], sendLat: [Double] = []
    private var maxInFlight = 0

    private init() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.resume()
        self.timer = timer
    }
    private var timer: DispatchSourceTimer?

    func captured(latencyMs: Double) { lock.lock(); captured += 1; capLat.append(latencyMs); lock.unlock() }
    func encoded(latencyMs: Double) { lock.lock(); encoded += 1; encLat.append(latencyMs); lock.unlock() }
    func sent(bytes n: Int, key: Bool, latencyMs: Double) {
        lock.lock(); sent += 1; bytes += n; sendLat.append(latencyMs); if key { keyframes += 1 }; lock.unlock()
    }
    /** Idade do quadro (desde a captura) no momento em que vai para o socket. */
    func age(ms: Double) { lock.lock(); ageLat.append(ms); lock.unlock() }
    func dropped(inFlight: Int) { lock.lock(); dropped += 1; lock.unlock() }
    func inFlight(_ n: Int) { lock.lock(); maxInFlight = max(maxInFlight, n); lock.unlock() }

    private func flush() {
        lock.lock()
        let now = hostMicros()
        let secs = Double(now - windowStart) / 1e6
        defer {
            windowStart = now
            captured = 0; encoded = 0; sent = 0; dropped = 0; bytes = 0; keyframes = 0; maxInFlight = 0
            capLat.removeAll(keepingCapacity: true); ageLat.removeAll(keepingCapacity: true); encLat.removeAll(keepingCapacity: true); sendLat.removeAll(keepingCapacity: true)
            lock.unlock()
        }
        guard captured + sent > 0, secs > 0, UserDefaults.standard.bool(forKey: "TMStats") else { return }
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        NSLog("STATS cap_fps=%@ enc_fps=%@ sent_fps=%@ drop=%d key=%d mbps=%@ cap_ms=%@/%@ enc_ms=%@/%@ send_ms=%@/%@ age_ms=%@/%@ inflight_max=%d",
              f(Double(captured) / secs), f(Double(encoded) / secs), f(Double(sent) / secs), dropped, keyframes,
              f(Double(bytes) * 8 / secs / 1e6),
              f(Self.avg(capLat)), f(Self.p95(capLat)), f(Self.avg(encLat)), f(Self.p95(encLat)),
              f(Self.avg(sendLat)), f(Self.p95(sendLat)), f(Self.avg(ageLat)), f(Self.p95(ageLat)), maxInFlight)
    }

    static func avg(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
    static func p95(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * 0.95))]
    }
}
