package io.github.prosamik.mirrorhowl.service

import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Build
import android.provider.Settings
import android.util.DisplayMetrics
import android.view.Display
import android.view.RoundedCorner
import android.view.Surface
import io.github.prosamik.mirrorhowl.protocol.DeviceInfo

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
            val display = context.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)
            val metrics = DisplayMetrics()
            @Suppress("DEPRECATION") display.getRealMetrics(metrics) // full screen including system bars
            val corner = if (Build.VERSION.SDK_INT >= 31) display.getRoundedCorner(RoundedCorner.POSITION_TOP_LEFT)?.radius else null
            return ScreenGeometry(metrics.widthPixels, metrics.heightPixels, metrics.densityDpi / 160.0, display.rotation, corner)
        }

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
