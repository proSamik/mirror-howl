package io.github.prosamik.mirrorhowl.protocol

import kotlinx.serialization.Serializable

// Android control messages (docs/android.md). Coordinates are dp ("points") with the origin at the top left of the
// screen as it is held now, the same units the Mac and its agents use for iPhone and iPad.

/** `touch` (0x60), binary: u8 phase, u8 pointer, f32 x, f32 y (10 bytes). Live mouse input from the Mac window. */
data class TouchEvent(val phase: Phase, val pointer: Int, val x: Float, val y: Float) {
    enum class Phase(val id: Int) { DOWN(0), MOVE(1), UP(2), CANCEL(3) }

    fun encoded(): ByteArray = ByteWriter(SIZE).u8(phase.id).u8(pointer).f32(x).f32(y).toByteArray()

    fun frame() = Frame(MessageType.TOUCH, Channel.CONTROL, encoded())

    companion object {
        const val SIZE = 10

        fun decode(payload: ByteArray): TouchEvent {
            val r = ByteReader(payload)
            val phaseId = r.u8()
            val phase = Phase.entries.firstOrNull { it.id == phaseId } ?: throw ProtocolException("Unknown touch phase $phaseId.")
            return TouchEvent(phase, r.u8(), r.f32(), r.f32())
        }
    }
}

/** One point of a stroke: where the finger is `t` milliseconds after the gesture starts. */
@Serializable
data class GesturePoint(val t: Long, val x: Double, val y: Double)

/** One finger. Between points it moves in a straight line; the same place at two times holds it there. */
@Serializable
data class GestureStroke(val points: List<GesturePoint>)

/** `gesture` (0x61): taps, long presses, swipes, drags and pinches, answered with `controlResult`. */
@Serializable
data class Gesture(val id: Long, val strokes: List<GestureStroke>)

/** `globalAction` (0x62). */
@Serializable
data class GlobalActionRequest(val action: String, val id: Long)

object GlobalActions {
    const val HOME = "home"
    const val BACK = "back"
    const val RECENTS = "recents"
    const val NOTIFICATIONS = "notifications"
    const val QUICK_SETTINGS = "quickSettings"
    const val LOCK_SCREEN = "lockScreen"
    const val SCREENSHOT = "screenshot"
    const val POWER_DIALOG = "powerDialog"
    val all = listOf(HOME, BACK, RECENTS, NOTIFICATIONS, QUICK_SETTINGS, LOCK_SCREEN, SCREENSHOT, POWER_DIALOG)

    /** `openApp:<package>` opens that app (the MCP tool launch_app). */
    const val OPEN_APP_PREFIX = "openApp:"
    private val packageName = Regex("^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$")

    /** The package an `openApp:` action names, or null when it is not one (or not a valid package name). */
    fun openAppPackage(action: String): String? {
        if (!action.startsWith(OPEN_APP_PREFIX)) return null
        return action.removePrefix(OPEN_APP_PREFIX).trim().takeIf { packageName.matches(it) }
    }
}

/**
 * The `rotate` global actions: `rotate` flips portrait and landscape, `rotate:<side>` turns to one side. Sides use the
 * Mac's (UIKit's) interface names; landscapeRight is the phone turned counter-clockwise, its top on the left
 * (Surface.ROTATION_90). Rotations are Surface.ROTATION_* (0 to 3) from the natural (portrait) orientation.
 */
object RotateAction {
    const val TOGGLE = "rotate"
    const val PREFIX = "rotate:"

    fun isRotate(action: String) = action == TOGGLE || action.startsWith(PREFIX)

    /** The rotation to turn to from [current], or null for an unknown side. */
    fun target(action: String, current: Int): Int? = when (action) {
        TOGGLE -> if (current % 2 == 0) 1 else 0
        PREFIX + "portrait" -> 0
        PREFIX + "landscapeRight" -> 1
        PREFIX + "portraitUpsideDown" -> 2
        PREFIX + "landscapeLeft" -> 3
        else -> null
    }
}

/**
 * `inputText` (0x63): types into the focused text field. `replace` swaps the whole content instead of inserting at
 * the cursor; `submit` then presses the keyboard's action key (Enter, Search, Send).
 */
@Serializable
data class InputText(val id: Long, val replace: Boolean? = null, val submit: Boolean? = null, val text: String)

/** `getUITree` (0x64): asks for the accessibility tree, answered with `uiTree`. */
@Serializable
data class GetUITree(val id: Long, val maxNodes: Int? = null)

/** `controlResult` (0x65), device to Mac: the answer to gesture, globalAction and inputText. */
@Serializable
data class ControlResult(val error: String? = null, val id: Long, val ok: Boolean)

/** A rectangle in dp. */
@Serializable
data class Bounds(val h: Double, val w: Double, val x: Double, val y: Double)

/** One accessibility node. Flags are present only when true, to keep the tree small for agents. */
@Serializable
data class UiNode(
    val bounds: Bounds,
    val checkable: Boolean? = null,
    val checked: Boolean? = null,
    val children: List<UiNode>? = null,
    val className: String? = null,
    val clickable: Boolean? = null,
    val contentDescription: String? = null,
    val editable: Boolean? = null,
    val enabled: Boolean? = null,
    val focused: Boolean? = null,
    val hint: String? = null,
    val longClickable: Boolean? = null,
    val packageName: String? = null,
    val scrollable: Boolean? = null,
    val selected: Boolean? = null,
    val text: String? = null,
    val viewId: String? = null,
)

/** One window on the screen: the app, the system bars, the keyboard, a dialog. */
@Serializable
data class UiWindow(val active: Boolean, val layer: Int, val root: UiNode? = null, val title: String? = null, val type: String)

/** `uiTree` (0x66), device to Mac. Windows are listed top first. */
@Serializable
data class UiTree(
    val error: String? = null,
    val id: Long,
    val nodeCount: Int,
    val orientation: Int,
    val screenHeightPoints: Double,
    val screenWidthPoints: Double,
    val truncated: Boolean,
    val windows: List<UiWindow>,
)

/** `controlState` (0x67), device to Mac: whether control (the accessibility service) is on, sent on every change. */
@Serializable
data class ControlState(val accessibility: Boolean, val screenSharing: Boolean)
