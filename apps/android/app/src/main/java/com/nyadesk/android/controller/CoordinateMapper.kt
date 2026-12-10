package com.nyadesk.android.controller

import kotlin.math.max
import kotlin.math.min

data class NormalizedPoint(
    val x: Double,
    val y: Double,
)

data class ViewPoint(
    val x: Float,
    val y: Float,
)

data class ViewportRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = (right - left).coerceAtLeast(0f)
    val height: Float get() = (bottom - top).coerceAtLeast(0f)

    fun contains(x: Float, y: Float): Boolean =
        x >= left && x <= right && y >= top && y <= bottom
}

/**
 * Pure-Kotlin aspect-ratio letterbox/pillarbox + pinch-zoom/pan coordinate mapper.
 *
 * Maps touch/mouse screen coordinates inside the host [RemoteSurfaceView] accurately to
 * normalized `[0.0, 1.0]` remote desktop coordinates (and vice versa for drawing overlays
 * such as the virtual touchpad cursor).
 */
class CoordinateMapper(
    private val minScale: Float = 1f,
    private val maxScale: Float = 5f,
) {
    var viewWidth: Float = 0f
        private set
    var viewHeight: Float = 0f
        private set
    var videoWidth: Int = 0
        private set
    var videoHeight: Int = 0
        private set

    var scale: Float = 1f
        private set
    var panX: Float = 0f
        private set
    var panY: Float = 0f
        private set

    fun setViewSize(width: Float, height: Float) {
        viewWidth = width.coerceAtLeast(0f)
        viewHeight = height.coerceAtLeast(0f)
        clampPan()
    }

    fun setVideoSize(width: Int, height: Int) {
        videoWidth = width.coerceAtLeast(0)
        videoHeight = height.coerceAtLeast(0)
        clampPan()
    }

    /**
     * Returns the base aspect-ratio-preserving (FitCenter) rectangle in view coordinates
     * at `scale = 1.0` and `pan = (0, 0)`.
     */
    fun baseVideoRect(): ViewportRect {
        if (viewWidth <= 0f || viewHeight <= 0f) {
            return ViewportRect(0f, 0f, 0f, 0f)
        }
        if (videoWidth <= 0 || videoHeight <= 0) {
            return ViewportRect(0f, 0f, viewWidth, viewHeight)
        }

        val viewAspect = viewWidth / viewHeight
        val videoAspect = videoWidth.toFloat() / videoHeight.toFloat()

        val fitW: Float
        val fitH: Float
        if (videoAspect > viewAspect) {
            // Letterboxed top/bottom
            fitW = viewWidth
            fitH = viewWidth / videoAspect
        } else {
            // Pillarboxed left/right
            fitH = viewHeight
            fitW = viewHeight * videoAspect
        }

        val left = (viewWidth - fitW) * 0.5f
        val top = (viewHeight - fitH) * 0.5f
        return ViewportRect(left, top, left + fitW, top + fitH)
    }

    /**
     * Returns the current video content rectangle in view coordinates after applying
     * [scale] and clamped [panX]/[panY].
     */
    fun transformedVideoRect(): ViewportRect {
        val base = baseVideoRect()
        if (base.width <= 0f || base.height <= 0f) return base

        val scaledW = base.width * scale
        val scaledH = base.height * scale
        val cx = viewWidth * 0.5f + panX
        val cy = viewHeight * 0.5f + panY
        val left = cx - scaledW * 0.5f
        val top = cy - scaledH * 0.5f
        return ViewportRect(left, top, left + scaledW, top + scaledH)
    }

    /**
     * Maps view-space coordinates `(viewX, viewY)` into normalized `[0.0, 1.0]` remote desktop coordinates.
     *
     * @param clampOutside when `true`, points in the letterbox/pillarbox margins clamp to the nearest
     *   video edge (ideal during drags); when `false`, returns `null` if the point lies outside the video rect.
     */
    fun viewToNormalized(
        viewX: Float,
        viewY: Float,
        clampOutside: Boolean = true,
    ): NormalizedPoint? {
        val rect = transformedVideoRect()
        if (rect.width <= 0f || rect.height <= 0f) return null

        if (!clampOutside && !rect.contains(viewX, viewY)) {
            return null
        }

        val nx = ((viewX - rect.left) / rect.width).toDouble().coerceIn(0.0, 1.0)
        val ny = ((viewY - rect.top) / rect.height).toDouble().coerceIn(0.0, 1.0)
        return NormalizedPoint(nx, ny)
    }

    /**
     * Maps normalized `[0.0, 1.0]` remote desktop coordinates into view-space pixels.
     */
    fun normalizedToView(normX: Double, normY: Double): ViewPoint {
        val rect = transformedVideoRect()
        val x = rect.left + (normX.coerceIn(0.0, 1.0) * rect.width).toFloat()
        val y = rect.top + (normY.coerceIn(0.0, 1.0) * rect.height).toFloat()
        return ViewPoint(x, y)
    }

    /**
     * Zooms by [scaleFactor] around the view-space focal point `(focusX, focusY)` so the
     * video pixel under the user's fingers stays anchored.
     */
    fun zoomAtFocus(scaleFactor: Float, focusX: Float, focusY: Float): Float {
        if (!scaleFactor.isFinite() || scaleFactor <= 0f) return scale
        val oldScale = scale
        val newScale = (oldScale * scaleFactor).coerceIn(minScale, maxScale)
        if (newScale == oldScale) return scale

        val ratio = newScale / oldScale
        val cx = viewWidth * 0.5f
        val cy = viewHeight * 0.5f
        val oldCenterX = cx + panX
        val oldCenterY = cy + panY

        // Keep the point under (focusX, focusY) stationary as we scale about the video center.
        val newCenterX = focusX - (focusX - oldCenterX) * ratio
        val newCenterY = focusY - (focusY - oldCenterY) * ratio

        scale = newScale
        panX = newCenterX - cx
        panY = newCenterY - cy
        clampPan()
        return scale
    }

    fun panBy(dx: Float, dy: Float) {
        if (!dx.isFinite() || !dy.isFinite()) return
        panX += dx
        panY += dy
        clampPan()
    }

    fun resetTransform() {
        scale = minScale
        panX = 0f
        panY = 0f
    }

    private fun clampPan() {
        val base = baseVideoRect()
        if (base.width <= 0f || base.height <= 0f || viewWidth <= 0f || viewHeight <= 0f) {
            panX = 0f
            panY = 0f
            return
        }
        val scaledW = base.width * scale
        val scaledH = base.height * scale
        val maxPanX = max(0f, (scaledW - viewWidth) * 0.5f)
        val maxPanY = max(0f, (scaledH - viewHeight) * 0.5f)
        panX = min(maxPanX, max(-maxPanX, panX))
        panY = min(maxPanY, max(-maxPanY, panY))
    }
}
