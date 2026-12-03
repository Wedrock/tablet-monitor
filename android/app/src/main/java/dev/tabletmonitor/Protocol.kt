package dev.tabletmonitor

import java.nio.ByteBuffer

/**
 * Protocolo entre o tablet e o Mac (tudo big-endian), sobre um único socket TCP
 * que passa pelo túnel "adb reverse tcp:7070 tcp:7070".
 *
 * Tablet -> Mac: mensagens de tamanho fixo, 9 bytes: [tipo u8][a: 4 bytes][b: 4 bytes]
 * Mac -> Tablet: [tipo u8][tamanho u32][payload]
 */
object Protocol {
    const val PORT = 7070

    // Tablet -> Mac
    const val HELLO: Byte = 0x01          // a = largura da tela (int), b = altura (int)
    const val KEYFRAME_REQUEST: Byte = 0x02
    const val PING: Byte = 0x03           // a,b = horário do tablet em µs (u64)
    const val MOVE: Byte = 0x10           // a = x, b = y (float, 0..1)
    const val DOWN: Byte = 0x11
    const val UP: Byte = 0x12
    const val CLICK: Byte = 0x13
    const val RIGHT_CLICK: Byte = 0x14
    const val SCROLL: Byte = 0x15         // a = dx, b = dy (float, fração da tela)

    // Mac -> Tablet
    const val CONFIG = 0x01               // largura u32, altura u32, tamSPS u32, SPS, PPS
    const val FRAME = 0x02                // flags u8 (1 = keyframe, 2 = empurrão), pts u64 (µs), H.264 Annex B
    const val CLOCK = 0x03                // horário do tablet u64 (eco do PING), horário do Mac u64 (µs)

    fun hello(width: Int, height: Int): ByteArray =
        ByteBuffer.allocate(9).put(HELLO).putInt(width).putInt(height).array()

    fun keyframeRequest(): ByteArray =
        ByteBuffer.allocate(9).put(KEYFRAME_REQUEST).putInt(0).putInt(0).array()

    fun ping(tabletUs: Long): ByteArray =
        ByteBuffer.allocate(9).put(PING).putLong(tabletUs).array()

    fun pointer(type: Byte, a: Float, b: Float): ByteArray =
        ByteBuffer.allocate(9).put(type).putFloat(a).putFloat(b).array()
}
