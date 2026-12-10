package io.github.prosamik.mirrorhowl.service

import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Build
import android.provider.Settings
import android.util.DisplayMetrics
import android.view.Display
import android.view.RoundedCorner
import android.view.Surface
import io.github.prosamik.mirrorhowl.protocol.Cutout
import io.github.prosamik.mirrorhowl.protocol.DeviceInfo
import io.github.prosamik.mirrorhowl.protocol.DisplayShape

/** The built-in screen as it is now: size in pixels in the current rotation, density, rotation. */
data class ScreenGeometry(val widthPx: Int, val heightPx: Int, val density: Double, val rotation: Int, val cornerRadiusPx: Int?) {
    val widthDp: Double get() = widthPx / density
    val heightDp: Double get() = heightPx / density

    /**
     * How the device is held, as the protocol's orientation numbers: 1 portrait, 3 upside down, 8 turned counter-
     * clockwise (Surface.ROTATION_90, top on the left), 6 turned clockwise. Relative to portrait, also on tablets
     * whose natural orientation is landscape.
     */
    val orientation: Int
        get() {
            val naturalLandscape = (rotation % 2 == 0) == (widthPx > heightPx)
            return when ((rotation + if (naturalLandscape) 1 else 0) % 4) {
                Surface.ROTATION_90 -> 8
                Surface.ROTATION_180 -> 3
                Surface.ROTATION_270 -> 6
                else -> 1
            }
        }

    companion object {
        fun read(context: Context): ScreenGeometry {
            val display = display(context)
            val metrics = DisplayMetrics()
            @Suppress("DEPRECATION") display.getRealMetrics(metrics) // full screen including system bars
            val corner = if (Build.VERSION.SDK_INT >= 31) display.getRoundedCorner(RoundedCorner.POSITION_TOP_LEFT)?.radius else null
            return ScreenGeometry(metrics.widthPixels, metrics.heightPixels, metrics.densityDpi / 160.0, display.rotation, corner)
        }

        /** The cutout of the upright screen, as fractions of it; null when the screen has none (or Android < 10). */
        fun cutout(context: Context, screen: ScreenGeometry = read(context)): Cutout? {
            val cutout = display(context).cutout ?: return null
            val rects = cutout.boundingRects.map { DisplayShape.naturalRect(it.left, it.top, it.right, it.bottom, screen.widthPx, screen.heightPx, screen.rotation) }
            if (rects.isEmpty()) return null
            // Path.approximate gives points along the outline; 0.5 px is finer than the Mac draws it.
            val path = if (Build.VERSION.SDK_INT >= 31) cutout.cutoutPath?.approximate(0.5f)?.let { DisplayShape.svgPath(it, screen.widthPx, screen.heightPx, screen.rotation) } else null
            return Cutout(path, rects)
        }

        /**
         * Corner radii in dp of the upright screen, from Android 12+. Older versions, and phones that report 0 for every
         * corner (the realme narzo N53 does), get [DEFAULT_CORNER_DP]: a typical phone corner beats a square one.
         */
        fun cornerRadii(context: Context, screen: ScreenGeometry = read(context)): List<Double> {
            val fallback = List(4) { DEFAULT_CORNER_DP }
            if (Build.VERSION.SDK_INT < 31) return fallback
            val display = display(context)
            val current = listOf(RoundedCorner.POSITION_TOP_LEFT, RoundedCorner.POSITION_TOP_RIGHT, RoundedCorner.POSITION_BOTTOM_RIGHT, RoundedCorner.POSITION_BOTTOM_LEFT)
                .map { (display.getRoundedCorner(it)?.radius ?: 0) / screen.density }
            return if (current.all { it == 0.0 }) fallback else DisplayShape.naturalCorners(current, screen.rotation)
        }

        const val DEFAULT_CORNER_DP = 24.0

        private fun display(context: Context): Display = context.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)

        /** "realme RMX3761" style: the name the user gave the phone, else maker and model. */
        fun deviceName(context: Context): String =
            Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() }
                ?: "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"

        /** Device info for the Mac. Sizes are for the screen held upright (portrait), like iOS sends them. */
        fun deviceInfo(context: Context, deviceId: String, screen: ScreenGeometry = read(context)): DeviceInfo {
            val shortPx = minOf(screen.widthPx, screen.heightPx)
            val longPx = maxOf(screen.widthPx, screen.heightPx)
            return DeviceInfo(
                appBundleId = context.packageName,
                cornerRadii = cornerRadii(context, screen),
                cutout = cutout(context, screen),
                deviceFamily = "android",
                deviceId = deviceId,
                displayCornerRadius = screen.cornerRadiusPx?.takeIf { it > 0 }?.let { it / screen.density },
                model = Build.MODEL,
                name = deviceName(context),
                orientation = screen.orientation,
                scale = screen.density,
                screenHeightPixels = longPx,
                screenHeightPoints = longPx / screen.density,
                screenWidthPixels = shortPx,
                screenWidthPoints = shortPx / screen.density,
                systemName = "Android",
                systemVersion = Build.VERSION.RELEASE,
            )
        }
    }
}
