package dev.tabletmonitor

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Decodificador H.264 em modo assíncrono, desenhando direto na Surface. */
class VideoDecoder(
    surface: Surface,
    width: Int,
    height: Int,
    sps: ByteArray,
    pps: ByteArray,
    private val onFrameDropped: () -> Unit,
) {
    private val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
    private val freeInputs = LinkedBlockingQueue<Int>()
    private val callbackThread = HandlerThread("decoder").apply { start() }
    @Volatile private var released = false
    private val queuedAt = ConcurrentHashMap<Long, Long>()
    private val fillers = ConcurrentHashMap.newKeySet<Long>()

    init {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setByteBuffer("csd-0", ByteBuffer.wrap(START_CODE + sps))
            setByteBuffer("csd-1", ByteBuffer.wrap(START_CODE + pps))
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, width * height)
            setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // tempo real
            setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt()) // clock máximo
            // O c2.qti.avc.decoder ignora KEY_LOW_LATENCY; estas chaves da Qualcomm fazem ele
            // devolver cada quadro na ordem de decodificação, sem segurar à espera do próximo.
            setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
        }
        codec.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(c: MediaCodec, index: Int) {
                freeInputs.offer(index)
            }

            override fun onOutputBufferAvailable(c: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                if (released) return
                val now = Stats.nowUs()
                val queued = queuedAt.remove(info.presentationTimeUs)
                val filler = fillers.remove(info.presentationTimeUs)
                if (queued != null && !filler) Stats.decoded((now - queued) / 1000.0, queuedAt.size)
                // Quadro atrasado e já existe outro mais novo no decodificador: não exibe,
                // para alcançar o tempo real em vez de mostrar uma fila de quadros velhos.
                val late = queued != null && now - queued > LATE_US && queuedAt.isNotEmpty()
                if (late) Stats.lateDropped() else if (!filler) Stats.rendered(info.presentationTimeUs, now)
                try {
                    // Horário explícito "agora": o PTS vem do relógio do Mac e não serve
                    // como horário de exibição aqui.
                    if (late) c.releaseOutputBuffer(index, false)
                    else c.releaseOutputBuffer(index, System.nanoTime())
                } catch (_: IllegalStateException) {
                }
            }

            override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {}
            override fun onOutputFormatChanged(c: MediaCodec, format: MediaFormat) {}
        }, Handler(callbackThread.looper))
        codec.configure(format, surface, null, 0)
        codec.start()
        val caps = codec.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val vendor = try { codec.supportedVendorParameters.filter { "low-latency" in it || "picture-order" in it } } catch (_: Exception) { emptyList() }
        android.util.Log.i("TMStats", "decoder=${codec.name} hw=${codec.codecInfo.isHardwareAccelerated} vendor=$vendor " +
            "lowLatency=${caps.isFeatureSupported(android.media.MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)} ${width}x$height")
    }

    fun queue(data: ByteArray, offset: Int, length: Int, ptsUs: Long, keyFrame: Boolean, filler: Boolean = false) {
        if (released) return
        val waitStart = Stats.nowUs()
        val index = freeInputs.poll(300, TimeUnit.MILLISECONDS)
        Stats.inputWait((Stats.nowUs() - waitStart) / 1000.0)
        if (index == null) {
            Stats.dropped()
            // Decodificador atrasado: descartar quebra a sequência, então pedimos um keyframe.
            onFrameDropped()
            return
        }
        try {
            val buffer = codec.getInputBuffer(index) ?: return
            buffer.clear()
            if (length > buffer.capacity()) {
                codec.queueInputBuffer(index, 0, 0, ptsUs, 0)
                onFrameDropped()
                return
            }
            buffer.put(data, offset, length)
            queuedAt[ptsUs] = Stats.nowUs()
            if (filler) fillers.add(ptsUs)
            if (queuedAt.size > 120) { queuedAt.clear(); fillers.clear() }
            codec.queueInputBuffer(index, 0, length, ptsUs, if (keyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
        } catch (_: IllegalStateException) {
        }
    }

    fun release() {
        if (released) return
        released = true
        try { codec.stop() } catch (_: Exception) {}
        try { codec.release() } catch (_: Exception) {}
        callbackThread.quitSafely()
    }

    private companion object {
        val START_CODE = byteArrayOf(0, 0, 0, 1)
        const val LATE_US = 50_000L
    }
}
