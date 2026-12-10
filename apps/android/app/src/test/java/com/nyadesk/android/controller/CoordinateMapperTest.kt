package com.nyadesk.android.controller

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class CoordinateMapperTest {

    @Test
    fun letterboxedPortraitViewMapsCenterAndCornersAccurately() {
        val mapper = CoordinateMapper()
        // 1080x2400 portrait phone viewing 1920x1080 (16:9) desktop -> fitted width=1080, height=607.5
        mapper.setViewSize(1080f, 2400f)
        mapper.setVideoSize(1920, 1080)

        val rect = mapper.baseVideoRect()
        assertEquals(0f, rect.left, 0.01f)
        assertEquals(1080f, rect.right, 0.01f)
        assertEquals(607.5f, rect.height, 0.1f)
        assertEquals((2400f - 607.5f) / 2f, rect.top, 0.1f)

        // Center of view -> (0.5, 0.5)
        val center = mapper.viewToNormalized(540f, 1200f, clampOutside = false)
        assertNotNull(center)
        assertEquals(0.5, center!!.x, 1e-4)
        assertEquals(0.5, center.y, 1e-4)

        // Top-left corner of fitted video -> (0.0, 0.0)
        val topLeft = mapper.viewToNormalized(rect.left, rect.top, clampOutside = false)
        assertNotNull(topLeft)
        assertEquals(0.0, topLeft!!.x, 1e-4)
        assertEquals(0.0, topLeft.y, 1e-4)

        // Inside top black letterbox bar -> null when clampOutside=false, clamped to y=0 when true
        assertNull(mapper.viewToNormalized(540f, 100f, clampOutside = false))
        val clamped = mapper.viewToNormalized(540f, 100f, clampOutside = true)
        assertNotNull(clamped)
        assertEquals(0.5, clamped!!.x, 1e-4)
        assertEquals(0.0, clamped.y, 1e-4)
    }

    @Test
    fun pillarboxedLandscapeViewMapsAccurately() {
        val mapper = CoordinateMapper()
        // 2400x1080 landscape phone viewing 1200x900 (4:3) desktop -> fitted height=1080, width=1440
        mapper.setViewSize(2400f, 1080f)
        mapper.setVideoSize(1200, 900)

        val rect = mapper.baseVideoRect()
        assertEquals(1440f, rect.width, 0.1f)
        assertEquals(1080f, rect.height, 0.1f)
        assertEquals(480f, rect.left, 0.1f)

        val rightEdge = mapper.viewToNormalized(480f + 1440f, 540f, clampOutside = false)
        assertNotNull(rightEdge)
        assertEquals(1.0, rightEdge!!.x, 1e-4)
        assertEquals(0.5, rightEdge.y, 1e-4)

        assertNull(mapper.viewToNormalized(100f, 540f, clampOutside = false))
    }

    @Test
    fun zoomAtFocusKeepsVideoPixelUnderFocalPointAnchored() {
        val mapper = CoordinateMapper(minScale = 1f, maxScale = 5f)
        mapper.setViewSize(1920f, 1080f)
        mapper.setVideoSize(1920, 1080)

        val focusX = 1440f // 0.75 normalized
        val focusY = 270f  // 0.25 normalized
        val before = mapper.viewToNormalized(focusX, focusY, clampOutside = false)!!
        assertEquals(0.75, before.x, 1e-4)
        assertEquals(0.25, before.y, 1e-4)

        val newScale = mapper.zoomAtFocus(scaleFactor = 2.0f, focusX = focusX, focusY = focusY)
        assertEquals(2.0f, newScale, 1e-4f)

        val after = mapper.viewToNormalized(focusX, focusY, clampOutside = false)!!
        assertEquals(before.x, after.x, 1e-3)
        assertEquals(before.y, after.y, 1e-3)

        // Round-trip inverse mapping matches focal point
        val viewPt = mapper.normalizedToView(after.x, after.y)
        assertEquals(focusX, viewPt.x, 0.5f)
        assertEquals(focusY, viewPt.y, 0.5f)
    }

    @Test
    fun zoomClampsBetweenOneAndTenTimes() {
        val mapper = CoordinateMapper(minScale = 1f, maxScale = 10f)
        mapper.setViewSize(1000f, 1000f)
        mapper.setVideoSize(1000, 1000)

        mapper.zoomAtFocus(50f, 500f, 500f)
        assertEquals(10f, mapper.scale, 1e-4f)

        mapper.zoomAtFocus(0.001f, 500f, 500f)
        assertEquals(1f, mapper.scale, 1e-4f)
    }

    @Test
    fun panClampsWithinZoomedBoundsAndResetRestoresIdentity() {
        val mapper = CoordinateMapper(minScale = 1f, maxScale = 4f)
        mapper.setViewSize(1000f, 1000f)
        mapper.setVideoSize(1000, 1000)

        // At 1x zoom, pan stays clamped at 0
        mapper.panBy(250f, -300f)
        assertEquals(0f, mapper.panX, 1e-4f)
        assertEquals(0f, mapper.panY, 1e-4f)

        // At 2x zoom, scaled size is 2000x2000 -> maxPan = 500 in each direction
        mapper.zoomAtFocus(2f, 500f, 500f)
        mapper.panBy(999f, -999f)
        assertEquals(500f, mapper.panX, 1e-3f)
        assertEquals(-500f, mapper.panY, 1e-3f)

        mapper.resetTransform()
        assertEquals(1f, mapper.scale, 1e-4f)
        assertEquals(0f, mapper.panX, 1e-4f)
        assertEquals(0f, mapper.panY, 1e-4f)
    }
}
