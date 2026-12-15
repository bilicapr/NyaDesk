package com.nyadesk.android.controller

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM coverage for the three-finger middle-button gesture (F-09 / AND-TOUCH-01, -02).
 * The tracker is the state used by TouchInputController; it has no Android dependencies.
 */
class ThreeFingerDragTrackerTest {

    private val slop = 22f

    @Test
    fun slowDragAccumulatesFromAnchorAndBecomesDragWithoutLosingPreThresholdTravel() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 100f, 200f, 1_000L)
        assertTrue(tracker.isPending)

        var dragSteps = 0
        var totalDx = 0f
        var totalDy = 0f
        var started = 0
        var firstStepDx = 0f
        // 60 Hz, 6 px per frame: every single frame is below the 22 px slop, but the
        // displacement from the gesture anchor grows past it after four frames.
        for (frame in 1..20) {
            val step = tracker.onPointersMove(3, 100f + frame * 6f, 200f, 1_000L + frame * 16L)
            if (step == null) {
                assertTrue("still pending at frame $frame", tracker.isPending)
                assertTrue("drift below slop at frame $frame", tracker.driftPx <= slop)
                continue
            }
            dragSteps++
            if (step.startedDrag) {
                started++
                firstStepDx = step.dxPx
                assertTrue(tracker.isDragging)
            }
            totalDx += step.dxPx
            totalDy += step.dyPx
            if (!step.startedDrag) {
                assertEquals("per-frame delta after the drag started", 6f, step.dxPx, 0.001f)
            }
            assertEquals("no vertical travel", 0f, step.dyPx, 0.001f)
        }

        assertEquals("exactly one PENDING -> DRAGGING transition", 1, started)
        assertEquals("17 frames after the first four", 17, dragSteps)
        // The drag starts on frame 4 (24 px from the anchor, first time above 22 px) and its
        // first step carries the whole pre-threshold travel, so the cursor covers all 120 px.
        assertEquals(24f, firstStepDx, 0.001f)
        assertEquals(120f, totalDx, 0.001f)
        assertEquals(0f, totalDy, 0.001f)
        assertTrue(tracker.isDragging)
        assertFalse(tracker.isPending)
    }

    @Test
    fun subSlopMovementStaysPendingAndCanStillBeATap() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 100f, 100f, 0L)
        assertNull(tracker.onPointersMove(3, 105f, 104f, 16L))
        assertNull(tracker.onPointersMove(3, 108f, 108f, 32L))
        assertTrue(tracker.isPending)
        assertTrue(tracker.driftPx <= slop)

        // The fingers lift: this is still a pending (tappable) gesture, not a drag.
        assertFalse(tracker.onPointerUp(2))
        assertFalse(tracker.isActive)
    }

    @Test
    fun boundaryIsInclusiveAndCrossingItStartsTheDrag() {
        val tracker = ThreeFingerDragTracker(20f)
        tracker.onPointersDown(3, 0f, 0f, 0L)
        // Exactly at the slop: still pending, no drag yet.
        assertNull(tracker.onPointersMove(3, 20f, 0f, 16L))
        assertTrue(tracker.isPending)
        assertEquals(20f, tracker.driftPx, 0.001f)

        val step = tracker.onPointersMove(3, 20.5f, 0f, 32L)
        assertNotNull(step)
        assertTrue(step!!.startedDrag)
        // The step is measured from the anchor, not from the 20 px sample.
        assertEquals(20.5f, step.dxPx, 0.001f)
        assertEquals(16L, step.dtMs)
        assertTrue(tracker.isDragging)
    }

    @Test
    fun diagonalDragUsesEuclideanDistanceFromTheAnchor() {
        val tracker = ThreeFingerDragTracker(20f)
        tracker.onPointersDown(3, 10f, 10f, 0L)
        // 12 px right + 12 px down each frame: 16.97 px from anchor after frame 1 (below 20),
        // 33.94 px after frame 2 (drag).
        assertNull(tracker.onPointersMove(3, 22f, 22f, 16L))
        val step = tracker.onPointersMove(3, 34f, 34f, 32L)
        assertNotNull(step)
        assertTrue(step!!.startedDrag)
        assertEquals(24f, step.dxPx, 0.001f)
        assertEquals(24f, step.dyPx, 0.001f)
    }

    @Test
    fun brokenGripEndsPendingSoRemainingFingersCannotBecomeADrag() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 100f, 100f, 0L)
        assertTrue(tracker.isPending)

        // One finger lifts at 50 ms (3 -> 2): the pending gesture is over.
        assertFalse(tracker.onPointerUp(2))
        assertFalse(tracker.isActive)
        assertFalse(tracker.isPending)

        // The two remaining fingers now move a long way and lift: nothing may turn into a drag.
        assertNull(tracker.onPointersMove(2, 300f, 300f, 80L))
        assertNull(tracker.onPointersMove(1, 400f, 400f, 120L))
        assertFalse(tracker.onPointerUp(1))
        assertFalse(tracker.isActive)
    }

    @Test
    fun liftingOneFingerEndsAnActiveDragAndReleasesTheButton() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 50f, 50f, 0L)
        assertNotNull(tracker.onPointersMove(3, 80f, 50f, 16L))
        assertTrue(tracker.isDragging)

        // 3 -> 2: the caller must release the middle button; afterwards the remaining fingers are inert.
        assertTrue(tracker.onPointerUp(2))
        assertFalse(tracker.isActive)
        assertNull(tracker.onPointersMove(2, 300f, 300f, 32L))
        assertFalse("a second pointer-up must not release the button twice", tracker.onPointerUp(1))
    }

    @Test
    fun aFourthFingerJoiningADragKeepsTheButtonHeldAndOnlyRebasesTheCentroid() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 100f, 100f, 0L)
        val first = tracker.onPointersMove(3, 130f, 100f, 16L)!!
        assertTrue(first.startedDrag)
        assertTrue(tracker.isDragging)

        // The fourth finger lands far away: the centroid jumps to 160 without any finger dragging.
        tracker.onPointersDown(4, 160f, 100f, 32L)
        assertTrue("extra finger must not reset the drag to PENDING", tracker.isDragging)
        assertEquals(0f, tracker.driftPx, 0.001f)

        val afterJoin = tracker.onPointersMove(4, 164f, 100f, 48L)!!
        assertFalse("must not re-emit MIDDLE down / restart the drag", afterJoin.startedDrag)
        assertEquals(4f, afterJoin.dxPx, 0.001f)
        assertEquals(100f + 30f, 100f + first.dxPx, 0.001f) // anchor travel was 30
        assertEquals(100f + 30f + 4f, 100f + first.dxPx + afterJoin.dxPx, 0.001f)
        assertTrue(tracker.isDragging)
        // 4 -> 3 pointers: the drag is still alive, the button stays down.
        assertFalse(tracker.onPointerUp(3))
        assertTrue(tracker.isDragging)
        // 3 -> 2 pointers: the grip breaks and the button must be released exactly once.
        assertTrue(tracker.onPointerUp(2))
        assertFalse(tracker.isActive)
    }

    @Test
    fun extraFingerWhilePendingReanchorsSoTheCentroidJumpDoesNotStartADrag() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(3, 100f, 100f, 0L)
        assertNull(tracker.onPointersMove(3, 110f, 100f, 16L))
        assertEquals(10f, tracker.driftPx, 0.001f)

        // Fourth finger lands at centroid 200: the 90 px jump of the average is not finger travel.
        tracker.onPointersDown(4, 200f, 100f, 32L)
        assertTrue(tracker.isPending)
        assertEquals(0f, tracker.driftPx, 0.001f)
        assertNull(tracker.onPointersMove(4, 215f, 100f, 48L))
        assertTrue(tracker.isPending)

        val step = tracker.onPointersMove(4, 223f, 100f, 64L)
        assertNotNull(step)
        assertTrue(step!!.startedDrag)
        assertEquals("step covers travel from the new anchor only", 23f, step.dxPx, 0.001f)
    }

    @Test
    fun pointerUpWhileThreeOrMoreRemainKeepsTheGestureAliveForReanchoring() {
        // Drag with four fingers, one lifts (4 -> 3): still a three-finger drag.
        val dragging = ThreeFingerDragTracker(slop)
        dragging.onPointersDown(3, 100f, 100f, 0L)
        dragging.onPointersMove(3, 130f, 100f, 16L)
        dragging.onPointersDown(4, 120f, 100f, 32L)
        assertFalse(dragging.onPointerUp(3))
        assertTrue(dragging.isDragging)
        dragging.reanchor(115f, 100f, 48L)
        val after = dragging.onPointersMove(3, 118f, 100f, 64L)!!
        assertFalse(after.startedDrag)
        assertEquals("only movement after the remaining-pointer centroid", 3f, after.dxPx, 0.001f)
        assertTrue(dragging.isDragging)

        // Pending with four fingers, one lifts (4 -> 3): still pending.
        val pending = ThreeFingerDragTracker(slop)
        pending.onPointersDown(4, 100f, 100f, 0L)
        pending.onPointersMove(4, 105f, 100f, 16L)
        assertFalse(pending.onPointerUp(3))
        assertTrue(pending.isPending)
        pending.reanchor(103f, 100f, 32L)
        assertNull(pending.onPointersMove(3, 103f + slop, 100f, 48L))
        val step = pending.onPointersMove(3, 103f + slop + 5f, 100f, 64L)
        assertNotNull(step)
        assertTrue(step!!.startedDrag)
        assertEquals(slop + 5f, step.dxPx, 0.001f)
    }

    @Test
    fun resetCancelsAnyPhaseAndIgnoresMovesOutsideATrackedGesture() {
        val tracker = ThreeFingerDragTracker(slop)
        assertNull(tracker.onPointersMove(3, 10f, 10f, 0L))
        assertFalse(tracker.onPointerUp(2))

        tracker.onPointersDown(3, 50f, 50f, 100L)
        assertNotNull(tracker.onPointersMove(3, 90f, 50f, 116L))
        assertTrue(tracker.isDragging)
        tracker.reset()
        assertFalse(tracker.isActive)
        assertEquals(0f, tracker.driftPx, 0.001f)
        assertNull(tracker.onPointersMove(3, 200f, 200f, 132L))
        assertFalse(tracker.onPointerUp(2))

        // Starting again must not inherit the old anchor (which would instantly trigger a drag).
        tracker.onPointersDown(3, 300f, 300f, 200L)
        assertTrue(tracker.isPending)
        assertNull(tracker.onPointersMove(3, 305f, 300f, 216L))
    }

    @Test
    fun fewerThanThreePointersNeverStartAGesture() {
        val tracker = ThreeFingerDragTracker(slop)
        tracker.onPointersDown(2, 10f, 10f, 0L)
        assertFalse(tracker.isActive)
        assertNull(tracker.onPointersMove(2, 100f, 100f, 16L))
        assertFalse(tracker.onPointerUp(1))
    }
}
