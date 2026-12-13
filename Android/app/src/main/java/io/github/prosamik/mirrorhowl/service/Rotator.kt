package io.github.prosamik.mirrorhowl.service

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.github.prosamik.mirrorhowl.protocol.RotateAction

/**
 * Rotate from the Mac (docs/android.md, "Rotate"). Android has no API to turn the screen for another app, and the
 * accessibility service cannot do it, so this turns off auto-rotate and sets the rotation (Settings.System
 * ACCELEROMETER_ROTATION and USER_ROTATION), which needs "Modify system settings" (WRITE_SETTINGS), allowed once by the
 * person. Turning back to portrait gives the person's own auto-rotate setting back.
 */
object Rotator {
    const val NEEDS_PERMISSION = "To rotate from the Mac, allow Mirror Howl to modify system settings on the phone " +
        "(Settings opens there; or open Mirror Howl and tap Allow Rotation), then rotate again."
    private const val PREFS = "rotation"
    /** Auto-rotate as the person had it before the Mac first turned the screen; kept until it is given back. */
    private const val AUTO_BEFORE = "autoRotateBefore"
    private const val SETTLE_MS = 900L
    private val main = Handler(Looper.getMainLooper())

    fun allowed(context: Context): Boolean = Settings.System.canWrite(context)

    /** Settings' "Modify system settings" page for Mirror Howl. From the background the accessibility service opens it. */
    fun openPermission(context: Context) {
        val intent = Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS, Uri.parse("package:" + context.packageName))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { ((context as? android.app.Activity) ?: ControlService.instance ?: context).startActivity(intent) }
    }

    /** Turns the screen for [action] and calls [done] on the main thread: null when it turned, else what to tell the Mac. */
    fun rotate(context: Context, action: String, done: (String?) -> Unit) {
        val now = ScreenGeometry.read(context).rotation
        val target = RotateAction.target(action, now)
            ?: return done("Unknown side in \"$action\". Use portrait, landscapeLeft, landscapeRight or portraitUpsideDown.")
        if (target == now) return done(null)
        if (!allowed(context)) {
            openPermission(context)
            return done(NEEDS_PERMISSION)
        }
        val resolver = context.contentResolver
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val autoNow = Settings.System.getInt(resolver, Settings.System.ACCELEROMETER_ROTATION, 1)
        val userNow = Settings.System.getInt(resolver, Settings.System.USER_ROTATION, 0)
        val firstTurn = !prefs.contains(AUTO_BEFORE)
        try {
            if (firstTurn) prefs.edit().putInt(AUTO_BEFORE, autoNow).apply()
            Settings.System.putInt(resolver, Settings.System.ACCELEROMETER_ROTATION, 0)
            Settings.System.putInt(resolver, Settings.System.USER_ROTATION, target)
        } catch (e: SecurityException) {
            return done(NEEDS_PERMISSION)
        }
        main.postDelayed({
            if (ScreenGeometry.read(context).rotation != target) {
                // The app in front keeps its own orientation (or the phone has no upside down): put everything back.
                Settings.System.putInt(resolver, Settings.System.USER_ROTATION, userNow)
                Settings.System.putInt(resolver, Settings.System.ACCELEROMETER_ROTATION, autoNow)
                if (firstTurn) prefs.edit().remove(AUTO_BEFORE).apply()
                done(if (target == 2) "This phone doesn't turn upside down here." else "This app doesn't rotate.")
                return@postDelayed
            }
            if (target == 0) giveBackAutoRotate(context)
            done(null)
        }, SETTLE_MS)
    }

    /** Back in portrait: auto-rotate as the person had it. */
    private fun giveBackAutoRotate(context: Context) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.contains(AUTO_BEFORE)) return
        Settings.System.putInt(context.contentResolver, Settings.System.ACCELEROMETER_ROTATION, prefs.getInt(AUTO_BEFORE, 1))
        prefs.edit().remove(AUTO_BEFORE).apply()
    }
}
