package dev.tabletmonitor

import android.view.Surface
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Conecta em 127.0.0.1:7070 (que o "adb reverse" leva até o Mac), recebe o vídeo
 * e envia os toques. Fica tentando reconectar enquanto estiver rodando.
 */
class StreamClient(
    private val surface: Surface,
    private val screenWidth: Int,
    private val screenHeight: Int,
    private val listener: Listener,
) {
    interface Listener {
        /** null = esconder a mensagem (vídeo rodando). */
        fun onStatus(text: String?)
        fun onVideoSize(width: Int, height: Int)
    }

    @Volatile private var running = true
    @Volatile private var socket: Socket? = null
    @Volatile private var output: OutputStream? = null
    private val writer = Executors.newSingleThreadExecutor()
    private val ticker = Executors.newSingleThreadScheduledExecutor().apply {
        scheduleAtFixedRate({
            if (output != null) send(Protocol.ping(Stats.nowUs()))
            Stats.maybeFlush()
        }, 500, 500, TimeUnit.MILLISECONDS)
    }
    private var decoder: VideoDecoder? = null
    private val thread = Thread(::loop, "stream-client").apply { start() }

    fun send(message: ByteArray) {
        val out = output ?: return
        try {
            writer.execute {
                try {
                    out.write(message)
                    out.flush()
                } catch (_: IOException) {
                }
            }
        } catch (_: Exception) {
            // executor já encerrado
        }
    }

    fun stop() {
        running = false
        try { socket?.close() } catch (_: IOException) {}
        thread.interrupt()
        writer.shutdownNow()
        ticker.shutdownNow()
    }

    private fun loop() {
        while (running) {
            listener.onStatus("Aguardando o Mac…\nConecte o cabo USB.")
            try {
                Socket().use { s ->
                    s.tcpNoDelay = true
                    s.connect(InetSocketAddress("127.0.0.1", Protocol.PORT), 2000)
                    socket = s
                    output = BufferedOutputStream(s.getOutputStream())
                    session(DataInputStream(BufferedInputStream(s.getInputStream(), 1 shl 17)))
                }
            } catch (_: IOException) {
            } catch (_: InterruptedException) {
            } finally {
                output = null
                socket = null
                decoder?.release()
                decoder = null
            }
            if (!running) break
            try { Thread.sleep(1000) } catch (_: InterruptedException) {}
        }
    }

    private fun session(input: DataInputStream) {
        send(Protocol.hello(screenWidth, screenHeight))
        listener.onStatus("Conectado. Aguardando imagem…")
        while (running) {
            val type = input.readUnsignedByte()
            val length = input.readInt()
            if (length < 0 || length > MAX_MESSAGE) throw IOException("mensagem inválida")
            val payload = ByteArray(length)
            input.readFully(payload)
            val arrivedUs = Stats.nowUs()
            when (type) {
                Protocol.CONFIG -> {
                    val buf = ByteBuffer.wrap(payload)
                    val width = buf.int
                    val height = buf.int
                    val spsLength = buf.int
                    val sps = ByteArray(spsLength).also { buf.get(it) }
                    val pps = ByteArray(buf.remaining()).also { buf.get(it) }
                    decoder?.release()
                    decoder = VideoDecoder(surface, width, height, sps, pps) {
                        send(Protocol.keyframeRequest())
                    }
                    listener.onVideoSize(width, height)
                    listener.onStatus(null)
                }
                Protocol.FRAME -> {
                    if (length < 9) continue
                    val key = (payload[0].toInt() and 1) == 1
                    val filler = (payload[0].toInt() and 2) == 2  // empurrão do encoder: fora das métricas
                    val pts = ByteBuffer.wrap(payload, 1, 8).long
                    if (!filler) Stats.received(length, pts, arrivedUs)
                    decoder?.queue(payload, 9, length - 9, pts, key, filler)
                }
                Protocol.CLOCK -> {
                    if (length < 16) continue
                    val buf = ByteBuffer.wrap(payload)
                    Stats.onClock(buf.long, buf.long)
                }
            }
        }
    }

    private companion object {
        const val MAX_MESSAGE = 32 * 1024 * 1024
    }
}
