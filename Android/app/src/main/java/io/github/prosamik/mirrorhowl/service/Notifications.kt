package io.github.prosamik.mirrorhowl.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import io.github.prosamik.mirrorhowl.R
import io.github.prosamik.mirrorhowl.ui.MainActivity

/** "Link from iPad" or "Photo from Mac" while the app is in the background; tapping it opens the app's Received list. */
object Notifications {
    private const val CHANNEL = "received"
    private var next = 100

    fun received(context: Context, title: String, text: String) {
        val nm = context.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Received files, links and text", NotificationManager.IMPORTANCE_DEFAULT))
        val open = PendingIntent.getActivity(context, 1, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val n = Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        runCatching { nm.notify(next++, n) }
    }
}
