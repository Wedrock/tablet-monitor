package dev.tabletmonitor

import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import kotlin.math.hypot

/**
 * Converte toques em ações de mouse:
 *  - toque rápido         -> clique (dois toques rápidos = duplo clique, o Mac resolve)
 *  - tocar e arrastar     -> arrastar com o botão esquerdo
 *  - segurar parado       -> clique direito
 *  - arrastar com 2 dedos -> rolagem
 */
class TouchTranslator(
    private val view: View,
    private val sink: (ByteArray) -> Unit,
) {
    private enum class Mode { IDLE, PENDING, DRAGGING, SCROLLING, DONE }

    private val slop = ViewConfiguration.get(view.context).scaledTouchSlop.toFloat()
    private val handler = Handler(Looper.getMainLooper())
    private var mode = Mode.IDLE
    private var startX = 0f
    private var startY = 0f
    private var lastCx = 0f
    private var lastCy = 0f

    private val longPress = Runnable {
        if (mode == Mode.PENDING) {
            sink(Protocol.pointer(Protocol.RIGHT_CLICK, nx(startX), ny(startY)))
            mode = Mode.DONE
        }
    }

    fun onTouch(e: MotionEvent) {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                mode = Mode.PENDING
                startX = e.x
                startY = e.y
                sink(Protocol.pointer(Protocol.MOVE, nx(e.x), ny(e.y)))
                handler.postDelayed(longPress, LONG_PRESS_MS)
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                handler.removeCallbacks(longPress)
                if (mode == Mode.PENDING) {
                    mode = Mode.SCROLLING
                    lastCx = centroidX(e)
                    lastCy = centroidY(e)
                }
            }

            MotionEvent.ACTION_MOVE -> when (mode) {
                Mode.PENDING -> if (e.pointerCount == 1 && hypot(e.x - startX, e.y - startY) > slop) {
                    handler.removeCallbacks(longPress)
                    mode = Mode.DRAGGING
                    sink(Protocol.pointer(Protocol.DOWN, nx(startX), ny(startY)))
                    sink(Protocol.pointer(Protocol.MOVE, nx(e.x), ny(e.y)))
                }

                Mode.DRAGGING -> sink(Protocol.pointer(Protocol.MOVE, nx(e.getX(0)), ny(e.getY(0))))

                Mode.SCROLLING -> if (e.pointerCount >= 2 && view.width > 0 && view.height > 0) {
                    val cx = centroidX(e)
                    val cy = centroidY(e)
                    sink(Protocol.pointer(Protocol.SCROLL, (cx - lastCx) / view.width, (cy - lastCy) / view.height))
                    lastCx = cx
                    lastCy = cy
                }

                else -> {}
            }

            MotionEvent.ACTION_POINTER_UP -> {
                if (mode == Mode.SCROLLING) mode = Mode.DONE
            }

            MotionEvent.ACTION_UP -> {
                handler.removeCallbacks(longPress)
                when (mode) {
                    Mode.PENDING -> sink(Protocol.pointer(Protocol.CLICK, nx(startX), ny(startY)))
                    Mode.DRAGGING -> sink(Protocol.pointer(Protocol.UP, nx(e.x), ny(e.y)))
                    else -> {}
                }
                mode = Mode.IDLE
            }

            MotionEvent.ACTION_CANCEL -> {
                handler.removeCallbacks(longPress)
                if (mode == Mode.DRAGGING) sink(Protocol.pointer(Protocol.UP, nx(e.x), ny(e.y)))
                mode = Mode.IDLE
            }
        }
    }

    private fun nx(x: Float) = if (view.width > 0) (x / view.width).coerceIn(0f, 1f) else 0f
    private fun ny(y: Float) = if (view.height > 0) (y / view.height).coerceIn(0f, 1f) else 0f

    private fun centroidX(e: MotionEvent): Float {
        var sum = 0f
        for (i in 0 until e.pointerCount) sum += e.getX(i)
        return sum / e.pointerCount
    }

    private fun centroidY(e: MotionEvent): Float {
        var sum = 0f
        for (i in 0 until e.pointerCount) sum += e.getY(i)
        return sum / e.pointerCount
    }

    private companion object {
        const val LONG_PRESS_MS = 550L
    }
}
