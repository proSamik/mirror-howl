package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Android control messages of docs/android.md. */
class ControlTest {
    @Test
    fun touchLayout() {
        val e = TouchEvent(TouchEvent.Phase.MOVE, 0, 120.5f, 300f)
        assertEquals("01" + "00" + "42f10000" + "43960000", e.encoded().toHex())
        assertEquals(e, TouchEvent.decode(e.encoded()))
        assertEquals("0000000c6000", e.frame().encoded().toHex().take(12))
        assertThrows(ProtocolException::class.java) { TouchEvent.decode(hex("09 00 00000000 00000000")) }
        assertThrows(ProtocolException::class.java) { TouchEvent.decode(hex("00 00 0000")) }
    }

    @Test
    fun jsonLayouts() {
        assertEquals("""{"id":3,"strokes":[{"points":[{"t":0,"x":100.0,"y":200.0},{"t":50,"x":100.0,"y":200.0}]}]}""",
            WireJson.encodeToString(Gesture.serializer(), GesturePlan.tap(3, 100.0, 200.0)))
        assertEquals(GesturePlan.tap(3, 100.0, 200.0),
            WireJson.decodeFromString(Gesture.serializer(), """{"id":3,"strokes":[{"points":[{"t":0,"x":100,"y":200},{"t":50,"x":100,"y":200}]}]}"""))
        assertEquals("""{"action":"home","id":4}""", WireJson.encodeToString(GlobalActionRequest.serializer(), GlobalActionRequest("home", 4)))
        assertEquals("""{"id":5,"submit":true,"text":"hi"}""", WireJson.encodeToString(InputText.serializer(), InputText(5, submit = true, text = "hi")))
        assertEquals("""{"id":6,"maxNodes":200}""", WireJson.encodeToString(GetUITree.serializer(), GetUITree(6, 200)))
        assertEquals("""{"id":5,"ok":true}""", WireJson.encodeToString(ControlResult.serializer(), ControlResult(id = 5, ok = true)))
        assertEquals("""{"error":"No text field has the focus.","id":5,"ok":false}""",
            WireJson.encodeToString(ControlResult.serializer(), ControlResult("No text field has the focus.", 5, false)))
        assertEquals("""{"accessibility":true,"screenSharing":false}""", WireJson.encodeToString(ControlState.serializer(), ControlState(true, false)))
        val node = UiNode(Bounds(10.0, 20.0, 1.0, 2.0), clickable = true, text = "OK")
        assertEquals("""{"bounds":{"h":10.0,"w":20.0,"x":1.0,"y":2.0},"clickable":true,"text":"OK"}""", WireJson.encodeToString(UiNode.serializer(), node))
    }

    @Test
    fun tapIsOneSegmentInPixels() {
        val s = GesturePlan.plan(GesturePlan.tap(1, 100.0, 200.0), scale = 2.0, widthPx = 720, heightPx = 1600)
        assertEquals(1, s.size)
        assertEquals(50L, s[0].durationMs)
        val p = s[0].pieces.single()
        assertEquals(GesturePlan.Px(200f, 400f), p.from); assertEquals(p.from, p.to)
        assertFalse(p.continuesPrevious); assertFalse(p.willContinue)
    }

    @Test
    fun aSinglePointBecomesA50msTap() {
        val g = Gesture(1, listOf(GestureStroke(listOf(GesturePoint(0, 10.0, 10.0)))))
        assertEquals(50L, GesturePlan.plan(g, 1.0, 100, 100).single().durationMs)
    }

    @Test
    fun dragHoldsThenMovesWithoutLifting() {
        val s = GesturePlan.plan(GesturePlan.drag(1, 10.0, 10.0, 110.0, 10.0, holdMs = 600, moveMs = 400), 1.0, 1000, 1000)
        assertEquals(listOf(600L, 400L), s.map { it.durationMs })
        val (hold, move) = s.map { it.pieces.single() }
        assertEquals(hold.from, hold.to); assertTrue(hold.willContinue); assertFalse(hold.continuesPrevious)
        assertTrue(move.continuesPrevious); assertFalse(move.willContinue)
        assertEquals(GesturePlan.Px(110f, 10f), move.to)
    }

    @Test
    fun pinchRunsTwoFingersInTheSameSegments() {
        val g = Gesture(2, listOf(
            GestureStroke(listOf(GesturePoint(0, 100.0, 100.0), GesturePoint(300, 50.0, 50.0))),
            GestureStroke(listOf(GesturePoint(0, 200.0, 200.0), GesturePoint(150, 225.0, 225.0), GesturePoint(300, 250.0, 250.0))),
        ))
        val s = GesturePlan.plan(g, 1.0, 1000, 1000)
        assertEquals(listOf(150L, 150L), s.map { it.durationMs })
        assertEquals(listOf(0, 1), s[0].pieces.map { it.stroke })
        assertEquals(GesturePlan.Px(75f, 75f), s[0].pieces[0].to) // halfway along the first finger's line
        assertTrue(s[1].pieces.all { it.continuesPrevious && !it.willContinue })
    }

    @Test
    fun pointsAreClampedToTheScreenAndBadGesturesRefused() {
        val s = GesturePlan.plan(GesturePlan.swipe(1, -5.0, 10.0, 900.0, 10.0), 1.0, 720, 1600)
        assertEquals(GesturePlan.Px(0f, 10f), s[0].pieces[0].from)
        assertEquals(GesturePlan.Px(719f, 10f), s[0].pieces[0].to)
        assertThrows(IllegalArgumentException::class.java) { GesturePlan.plan(Gesture(1, emptyList()), 1.0, 10, 10) }
        assertThrows(IllegalArgumentException::class.java) {
            GesturePlan.plan(Gesture(1, listOf(GestureStroke(listOf(GesturePoint(10, 0.0, 0.0), GesturePoint(5, 0.0, 0.0))))), 1.0, 10, 10)
        }
        assertThrows(IllegalArgumentException::class.java) { GesturePlan.plan(GesturePlan.tap(1, 0.0, 0.0, 61_000), 1.0, 10, 10) }
    }

    /** launch_app from the Mac: `openApp:<package>` as a global action, with the package name checked. */
    @Test
    fun openAppActionNamesAPackage() {
        assertEquals("com.android.settings", GlobalActions.openAppPackage("openApp:com.android.settings"))
        assertEquals("com.whatsapp", GlobalActions.openAppPackage("openApp: com.whatsapp "))
        assertEquals(null, GlobalActions.openAppPackage("home"))
        assertEquals(null, GlobalActions.openAppPackage("openApp:"))
        assertEquals(null, GlobalActions.openAppPackage("openApp:settings"))
        assertEquals(null, GlobalActions.openAppPackage("openApp:com.android.settings/.Settings"))
        assertEquals(null, GlobalActions.openAppPackage("openApp:1com.bad"))
        assertFalse(GlobalActions.all.any { it.startsWith(GlobalActions.OPEN_APP_PREFIX) })
    }

    @Test
    fun rotateActions() {
        assertTrue(RotateAction.isRotate("rotate") && RotateAction.isRotate("rotate:portrait"))
        assertFalse(RotateAction.isRotate("home") || RotateAction.isRotate("rotated"))
        // Toggle: portrait (0) or upside down (2) to landscape (1); either landscape back to portrait.
        assertEquals(1, RotateAction.target("rotate", 0))
        assertEquals(1, RotateAction.target("rotate", 2))
        assertEquals(0, RotateAction.target("rotate", 3))
        // The Mac's landscapeRight is the phone turned counter-clockwise: ROTATION_90.
        assertEquals(1, RotateAction.target("rotate:landscapeRight", 0))
        assertEquals(3, RotateAction.target("rotate:landscapeLeft", 0))
        assertEquals(2, RotateAction.target("rotate:portraitUpsideDown", 0))
        assertEquals(0, RotateAction.target("rotate:portrait", 1))
        assertEquals(null, RotateAction.target("rotate:sideways", 0))
    }
}
