package io.github.prosamik.mirrorhowl.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ActivityNotFoundException
import android.content.Intent
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import io.github.prosamik.mirrorhowl.protocol.Bounds
import io.github.prosamik.mirrorhowl.protocol.Gesture
import io.github.prosamik.mirrorhowl.protocol.GesturePlan
import io.github.prosamik.mirrorhowl.protocol.GlobalActions
import io.github.prosamik.mirrorhowl.protocol.InputText
import io.github.prosamik.mirrorhowl.protocol.TouchEvent
import io.github.prosamik.mirrorhowl.protocol.UiNode
import io.github.prosamik.mirrorhowl.protocol.UiTree
import io.github.prosamik.mirrorhowl.protocol.UiWindow

/**
 * Control from the Mac, through Android's accessibility API (no developer options needed): gestures, global
 * actions, typing into the focused field, the window tree for agents, and tapping Start on the screen-sharing
 * consent, but only when the Mac just asked to share and the dialog names this app.
 */
class ControlService : AccessibilityService() {
    override fun onServiceConnected() {
        instance = this
        MirrorEngine.controlChanged()
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        MirrorEngine.controlChanged()
        super.onDestroy()
    }

    override fun onInterrupt() {}

    override fun onAccessibilityEvent(event: AccessibilityEvent) {
        if (SystemClock.uptimeMillis() < consentDeadline) tapConsentStart()
    }

    // MARK: Gestures

    private fun screen() = ScreenGeometry.read(this)

    /** Runs a planned gesture, one segment after another; `done` gets null or the error. */
    fun perform(g: Gesture, done: (String?) -> Unit) {
        val s = screen()
        val segments = try { GesturePlan.plan(g, s.density, s.widthPx, s.heightPx) } catch (e: IllegalArgumentException) { done(e.message); return }
        if (segments.isEmpty()) { done("The gesture is empty."); return }
        val strokes = arrayOfNulls<GestureDescription.StrokeDescription>(g.strokes.size)
        fun run(i: Int) {
            if (i == segments.size) { done(null); return }
            val seg = segments[i]
            val builder = GestureDescription.Builder()
            for (p in seg.pieces) {
                val path = Path().apply { moveTo(p.from.x, p.from.y); lineTo(p.to.x, p.to.y) }
                val previous = strokes[p.stroke]
                val stroke = if (p.continuesPrevious && previous != null) previous.continueStroke(path, 0, seg.durationMs, p.willContinue)
                else GestureDescription.StrokeDescription(path, 0, seg.durationMs, p.willContinue)
                strokes[p.stroke] = stroke
                builder.addStroke(stroke)
            }
            val sent = dispatchGesture(builder.build(), object : GestureResultCallback() {
                override fun onCompleted(d: GestureDescription) = run(i + 1)
                override fun onCancelled(d: GestureDescription) = done("The gesture was interrupted (a touch on the phone or another gesture).")
            }, null)
            if (!sent) done("Android refused the gesture.")
        }
        run(0)
    }

    // Live touch from the Mac's mouse: one finger, continued in short strokes so it never lifts in between. A
    // segment that is still running when the next event comes is followed as soon as it completes.
    private var liveStroke: GestureDescription.StrokeDescription? = null
    private var liveBusy = false
    private var liveLast: Pair<Float, Float>? = null
    private var livePending: TouchEvent? = null
    private var liveLastTime = 0L

    fun touch(e: TouchEvent) {
        if (e.pointer != 0) return // one finger for now
        if (liveBusy) {
            // Keep the newest move; never lose a down, up or cancel.
            val p = livePending
            if (p == null || p.phase == TouchEvent.Phase.MOVE) livePending = e
            return
        }
        val s = screen()
        val x = (e.x * s.density).toFloat().coerceIn(0f, s.widthPx - 1f)
        val y = (e.y * s.density).toFloat().coerceIn(0f, s.heightPx - 1f)
        val now = SystemClock.uptimeMillis()
        val last = liveLast
        val previous = liveStroke
        val (path, willContinue) = when (e.phase) {
            TouchEvent.Phase.DOWN -> Path().apply { moveTo(x, y); lineTo(x, y) } to true
            TouchEvent.Phase.MOVE -> {
                if (previous == null || last == null) return
                Path().apply { moveTo(last.first, last.second); lineTo(x, y) } to true
            }
            TouchEvent.Phase.UP, TouchEvent.Phase.CANCEL -> {
                if (previous == null || last == null) return
                Path().apply { moveTo(last.first, last.second); lineTo(x, y) } to false
            }
        }
        val duration = if (e.phase == TouchEvent.Phase.DOWN) 1L else (now - liveLastTime).coerceIn(1, 50)
        val stroke = if (e.phase != TouchEvent.Phase.DOWN && previous != null) previous.continueStroke(path, 0, duration, willContinue)
        else GestureDescription.StrokeDescription(path, 0, duration, true)
        liveStroke = if (willContinue) stroke else null
        liveLast = if (willContinue) x to y else null
        liveLastTime = now
        liveBusy = true
        val ok = dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), object : GestureResultCallback() {
            override fun onCompleted(d: GestureDescription) = next()
            override fun onCancelled(d: GestureDescription) { liveStroke = null; liveLast = null; next() }
        }, null)
        if (!ok) { liveStroke = null; liveLast = null; liveBusy = false }
    }

    private fun next() {
        liveBusy = false
        livePending?.let { livePending = null; touch(it) }
    }

    fun globalAction(name: String): String? {
        if (name.startsWith(GlobalActions.OPEN_APP_PREFIX)) {
            val pkg = GlobalActions.openAppPackage(name) ?: return "\"${name.removePrefix(GlobalActions.OPEN_APP_PREFIX)}\" is not an Android package name (for example com.android.settings)."
            return openApp(pkg)
        }
        val action = when (name) {
            GlobalActions.HOME -> GLOBAL_ACTION_HOME
            GlobalActions.BACK -> GLOBAL_ACTION_BACK
            GlobalActions.RECENTS -> GLOBAL_ACTION_RECENTS
            GlobalActions.NOTIFICATIONS -> GLOBAL_ACTION_NOTIFICATIONS
            GlobalActions.QUICK_SETTINGS -> GLOBAL_ACTION_QUICK_SETTINGS
            GlobalActions.LOCK_SCREEN -> GLOBAL_ACTION_LOCK_SCREEN
            GlobalActions.SCREENSHOT -> GLOBAL_ACTION_TAKE_SCREENSHOT
            GlobalActions.POWER_DIALOG -> GLOBAL_ACTION_POWER_DIALOG
            else -> return "Unknown action \"$name\". Use one of: ${GlobalActions.all.joinToString(", ")}."
        }
        return if (performGlobalAction(action)) null else "Android did not run $name."
    }

    /**
     * Opens an app by package name, or brings it to the front. An enabled accessibility service may start activities
     * from the background; starting one needs no package visibility (only looking it up does, hence the fallback).
     */
    private fun openApp(pkg: String): String? {
        val intent = packageManager.getLaunchIntentForPackage(pkg)
            ?: Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER).setPackage(pkg)
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
        return try {
            startActivity(intent)
            null
        } catch (e: ActivityNotFoundException) {
            "No app with the package name $pkg is installed (or it has no launcher entry)."
        } catch (e: SecurityException) {
            "Android did not let Mirror Howl open $pkg."
        }
    }

    // MARK: Text

    /** Types into the focused text field: inserts at the cursor (or replaces the selection, or everything). */
    fun inputText(t: InputText): String? {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return "No text field has the focus. Tap one first."
        if (!node.isEditable) return "The focused element is not a text field."
        val current = if (node.isShowingHintText) "" else node.text?.toString() ?: ""
        val start = node.textSelectionStart.takeIf { it in 0..current.length } ?: current.length
        val end = node.textSelectionEnd.takeIf { it in start..current.length } ?: start
        val value = if (t.replace == true) t.text else current.substring(0, start) + t.text + current.substring(end)
        val args = Bundle().apply { putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value) }
        if (!node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) return "The text field did not take the text."
        val cursor = if (t.replace == true) value.length else start + t.text.length
        node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, cursor)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, cursor)
        })
        if (t.submit == true) {
            val enter = Build.VERSION.SDK_INT >= 30 && node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
            if (!enter) return "The text was typed, but this field has no Enter action."
        }
        return null
    }

    // MARK: Tree

    fun tree(id: Long, maxNodes: Int): UiTree {
        val s = screen()
        var count = 0
        var truncated = false
        fun node(n: AccessibilityNodeInfo, depth: Int): UiNode? {
            if (!n.isVisibleToUser) return null
            if (count >= maxNodes) { truncated = true; return null }
            count++
            val r = Rect().also { n.getBoundsInScreen(it) }
            val kids = if (depth < 60) (0 until n.childCount).mapNotNull { i -> n.getChild(i)?.let { node(it, depth + 1) } } else emptyList()
            fun flag(b: Boolean) = if (b) true else null
            return UiNode(
                bounds = Bounds(h = r.height() / s.density, w = r.width() / s.density, x = r.left / s.density, y = r.top / s.density),
                checkable = flag(n.isCheckable),
                checked = flag(n.isChecked),
                children = kids.ifEmpty { null },
                className = n.className?.toString()?.substringAfterLast('.'),
                clickable = flag(n.isClickable),
                contentDescription = n.contentDescription?.toString()?.takeIf { it.isNotBlank() },
                editable = flag(n.isEditable),
                enabled = if (n.isEnabled) null else false,
                focused = flag(n.isFocused),
                hint = n.hintText?.toString()?.takeIf { it.isNotBlank() },
                longClickable = flag(n.isLongClickable),
                packageName = if (depth == 0) n.packageName?.toString() else null,
                scrollable = flag(n.isScrollable),
                selected = flag(n.isSelected),
                text = if (n.isShowingHintText) null else n.text?.toString()?.takeIf { it.isNotBlank() },
                viewId = n.viewIdResourceName?.substringAfter(":id/"),
            )
        }
        val windows = windows.sortedByDescending { it.layer }.map { w ->
            UiWindow(active = w.isActive, layer = w.layer, root = w.root?.let { node(it, 0) }, title = w.title?.toString(), type = windowType(w.type))
        }
        return UiTree(id = id, nodeCount = count, orientation = s.orientation, screenHeightPoints = s.heightDp, screenWidthPoints = s.widthDp,
            truncated = truncated, windows = windows)
    }

    private fun windowType(t: Int) = when (t) {
        AccessibilityWindowInfo.TYPE_APPLICATION -> "application"
        AccessibilityWindowInfo.TYPE_INPUT_METHOD -> "keyboard"
        AccessibilityWindowInfo.TYPE_SYSTEM -> "system"
        AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY -> "accessibilityOverlay"
        AccessibilityWindowInfo.TYPE_SPLIT_SCREEN_DIVIDER -> "splitScreenDivider"
        AccessibilityWindowInfo.TYPE_MAGNIFICATION_OVERLAY -> "magnificationOverlay"
        else -> "other"
    }

    // MARK: Screen-sharing consent

    /**
     * Taps Start on the system's screen-sharing dialog. Only within a few seconds after the Mac asked to share, only
     * in a system window that names this app, and only on a button that says Start (or Start now, Share screen).
     */
    private fun tapConsentStart() {
        for (w in windows) {
            val root = w.root ?: continue
            val pkg = root.packageName?.toString() ?: continue
            if (pkg == packageName || !(pkg.startsWith("com.android") || pkg.contains("systemui", true) || pkg.contains("permissioncontroller"))) continue
            if (root.findAccessibilityNodeInfosByText(getString(io.github.prosamik.mirrorhowl.R.string.app_name)).isEmpty()) continue
            // Android 14+ may offer "A single app" or "Entire screen": the app asks for the entire screen already.
            val button = CONSENT_WORDS.firstNotNullOfOrNull { word ->
                root.findAccessibilityNodeInfosByText(word).firstOrNull { it.isClickable && it.isEnabled && it.text?.toString()?.trim().equals(word, true) }
            } ?: continue
            if (button.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                Log.i(TAG, "tapped \"${button.text}\" on the screen-sharing dialog")
                consentDeadline = 0
                return
            }
        }
    }

    companion object {
        private const val TAG = "ControlService"
        private val CONSENT_WORDS = listOf("Start now", "Start", "Share screen", "Start recording")
        @Volatile var instance: ControlService? = null
            private set
        /** Until then (uptime ms) the service taps Start on the consent dialog. Set when the Mac asks to share. */
        @Volatile var consentDeadline = 0L

        val isOn: Boolean get() = instance != null
    }
}
