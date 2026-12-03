package dev.tabletmonitor

import android.util.Log
import java.util.Locale

/**
 * Métricas do lado do tablet, escritas no logcat (tag TMStats) a cada 2 s.
 * Os tempos "desde a captura" usam o relógio do Mac, convertido com o offset
 * medido por ping (a amostra com menor ida e volta vence).
 */
object Stats {
    private const val TAG = "TMStats"

    fun nowUs(): Long = System.nanoTime() / 1000

    // --- relógio ---
    @Volatile private var offsetUs = 0L     // relógio do Mac − relógio do tablet
    @Volatile var clockReady = false; private set
    private var bestRtt = Long.MAX_VALUE
    private var bestRttAt = 0L

    @Synchronized fun onClock(tabletSentUs: Long, macUs: Long) {
        val now = nowUs()
        val rtt = now - tabletSentUs
        // Aceita amostra melhor, ou renova a cada 10 s para seguir deriva.
        if (rtt <= bestRtt || now - bestRttAt > 10_000_000) {
            bestRtt = rtt
            bestRttAt = now
            offsetUs = macUs - (tabletSentUs + rtt / 2)
            clockReady = true
        }
    }

    /** ms desde a captura no Mac (pts) até `tabletUs`. */
    fun sinceCapture(ptsUs: Long, tabletUs: Long): Double = (tabletUs + offsetUs - ptsUs) / 1000.0

    // --- janela ---
    private var windowStart = nowUs()
    private var rx = 0; private var rxBytes = 0L; private var rendered = 0; private var decoded = 0
    private var dropped = 0; private var lateDropped = 0
    private val arrive = ArrayList<Double>(); private val wait = ArrayList<Double>()
    private val dec = ArrayList<Double>(); private val glass = ArrayList<Double>()
    private var maxPending = 0

    @Synchronized fun received(bytes: Int, ptsUs: Long, atUs: Long) {
        rx++; rxBytes += bytes
        if (clockReady) arrive += sinceCapture(ptsUs, atUs)
    }
    @Synchronized fun inputWait(ms: Double) { wait += ms }
    @Synchronized fun decoded(ms: Double, pending: Int) { decoded++; dec += ms; if (pending > maxPending) maxPending = pending }
    @Synchronized fun rendered(ptsUs: Long, atUs: Long) { rendered++; if (clockReady) glass += sinceCapture(ptsUs, atUs) }
    @Synchronized fun dropped() { dropped++ }
    @Synchronized fun lateDropped() { lateDropped++ }

    @Synchronized fun maybeFlush() {
        val now = nowUs()
        val secs = (now - windowStart) / 1e6
        if (secs < 2.0) return
        if (rx > 0) {
            Log.i(TAG, String.format(Locale.US,
                "STATS rx_fps=%.1f dec_fps=%.1f disp_fps=%.1f mbps=%.1f drop=%d late=%d " +
                    "arrive_ms=%.1f/%.1f wait_ms=%.1f/%.1f dec_ms=%.1f/%.1f glass_ms=%.1f/%.1f pending_max=%d rtt_ms=%.2f",
                rx / secs, decoded / secs, rendered / secs, rxBytes * 8 / secs / 1e6, dropped, lateDropped,
                avg(arrive), p95(arrive), avg(wait), p95(wait), avg(dec), p95(dec), avg(glass), p95(glass),
                maxPending, bestRtt / 1000.0))
        }
        windowStart = now
        rx = 0; rxBytes = 0; rendered = 0; decoded = 0; dropped = 0; lateDropped = 0; maxPending = 0
        arrive.clear(); wait.clear(); dec.clear(); glass.clear()
    }

    private fun avg(v: List<Double>) = if (v.isEmpty()) 0.0 else v.sum() / v.size
    private fun p95(v: List<Double>): Double {
        if (v.isEmpty()) return 0.0
        val s = v.sorted()
        return s[minOf(s.size - 1, (s.size * 0.95).toInt())]
    }
}
