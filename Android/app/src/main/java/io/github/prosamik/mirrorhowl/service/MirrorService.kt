package io.github.prosamik.mirrorhowl.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleService
import io.github.prosamik.mirrorhowl.R
import io.github.prosamik.mirrorhowl.ui.MainActivity

/**
 * Keeps the connection to the Mac alive while the app is in the background, with the service types Android
 * requires for what runs: connectedDevice always, mediaProjection while the screen is shared, camera while the
 * camera streams. It is also the lifecycle the camera is bound to.
 */
class MirrorService : LifecycleService() {
    override fun onCreate() {
        super.onCreate()
        instance = this
        val channel = NotificationChannel(CHANNEL, getString(R.string.notification_channel), NotificationManager.IMPORTANCE_LOW)
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        if (!apply(projection = false, camera = false)) stopSelf()
        return START_STICKY
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    /** Puts the service in the foreground with the types needed now. False when Android does not allow it. */
    private fun apply(projection: Boolean, camera: Boolean): Boolean {
        val s = MirrorEngine.state.value
        if (!s.paired) { ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE); stopSelf(); return true }
        var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        if (projection || s.sharing || s.sharingStarting) types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        if ((camera || s.cameraOn) && ContextCompat.checkSelfPermission(this, android.Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        }
        if (!projection && !s.sharing) types = types and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION.inv()
        return try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification(s), types)
            true
        } catch (e: Exception) {
            Log.w(TAG, "foreground types $types refused: ${e.message}")
            false
        }
    }

    private fun notification(s: EngineState): Notification {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val text = buildList {
            add(if (s.connected) "Connected to ${s.macName ?: "your Mac"}" else s.status)
            if (s.sharing) add("sharing the screen")
            if (s.cameraOn) add("camera on")
        }.joinToString(", ")
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(text)
            .setContentIntent(open)
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "MirrorService"
        private const val CHANNEL = "connection"
        private const val NOTIFICATION_ID = 1
        @Volatile var instance: MirrorService? = null
            private set

        /**
         * Starts the service, or updates its types. Returns false when Android refused a type (camera from the
         * background): the caller then opens a screen first.
         */
        fun refresh(context: Context, projection: Boolean = false, camera: Boolean = false): Boolean {
            val svc = instance
            if (svc == null) {
                if (!MirrorEngine.state.value.paired) return true
                return runCatching { ContextCompat.startForegroundService(context, Intent(context, MirrorService::class.java)) }.isSuccess && !camera
            }
            return svc.apply(projection, camera)
        }
    }
}
