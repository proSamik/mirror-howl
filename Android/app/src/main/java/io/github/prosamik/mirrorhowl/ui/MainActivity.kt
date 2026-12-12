package io.github.prosamik.mirrorhowl.ui

import android.Manifest
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import io.github.prosamik.mirrorhowl.BuildConfig
import io.github.prosamik.mirrorhowl.protocol.PairLink
import io.github.prosamik.mirrorhowl.service.ControlService
import io.github.prosamik.mirrorhowl.service.MirrorEngine
import io.github.prosamik.mirrorhowl.service.MirrorService

class MainActivity : ComponentActivity() {
    private val permissions = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        MirrorEngine.finder.refresh()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        MirrorEngine.init(this)
        askPermissions()
        setContent { MirrorTheme { AppScreen(actions) } }
        handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        MirrorEngine.setInFront(true)
        MirrorService.refresh(this) // start the foreground service while the app is visible
    }

    override fun onStop() {
        MirrorEngine.setInFront(false)
        super.onStop()
    }

    /** Notifications (the connection notice) and, on Android 17, local network access. Asked once. */
    private fun askPermissions() {
        val wanted = buildList {
            if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
            if (Build.VERSION.SDK_INT >= 37) add("android.permission.ACCESS_LOCAL_NETWORK")
        }.filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (wanted.isNotEmpty()) permissions.launch(wanted.toTypedArray())
    }

    /** A pairing link (the Mac's QR code, opened by the Camera app or Lens), or photos and files shared from other apps. */
    private fun handleIntent(intent: Intent?) {
        if (intent?.action == Intent.ACTION_VIEW) {
            intent.dataString?.let(PairLink::parse)?.let(MirrorEngine::openLink)
            return
        }
        val uris = when (intent?.action) {
            Intent.ACTION_SEND -> listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
            Intent.ACTION_SEND_MULTIPLE -> IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else -> emptyList()
        }
        // Links and text (Chrome's Share, notes): EXTRA_TEXT, sent like AirDrop.
        val text = if (intent?.action == Intent.ACTION_SEND && uris.isEmpty()) intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf { it.isNotBlank() } else null
        // Test hooks, debug builds only (R8 drops them from release) and only while USB or wireless debugging is on.
        val adb = BuildConfig.DEBUG && Settings.Global.getInt(contentResolver, Settings.Global.ADB_ENABLED, 0) == 1
        // `--ez mirrorhowl.cleanTest true` removes test files and items ("mh-test", "mh-agent-test").
        if (adb && intent?.getBooleanExtra("mirrorhowl.cleanTest", false) == true) { MirrorEngine.cleanTestData(); return }
        if (uris.isEmpty() && text == null) return
        // `adb shell am start ... --es mirrorhowl.sendTo <device id or mac>` sends without the picker (also while the
        // phone is locked).
        val testTarget = if (adb) intent?.getStringExtra("mirrorhowl.sendTo") else null
        if (testTarget != null) MirrorEngine.testSend(testTarget, uris, listOfNotNull(text)) else MirrorEngine.share(uris, listOfNotNull(text))
    }

    private val actions = object : AppActions {
        override fun openAccessibilitySettings() {
            val component = ComponentName(this@MainActivity, ControlService::class.java).flattenToString()
            // Straight to this service's page where Android has it, else the list.
            val details = Intent("android.settings.ACCESSIBILITY_DETAILS_SETTINGS").putExtra(Intent.EXTRA_COMPONENT_NAME, component)
            runCatching { startActivity(details) }.onFailure { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
        }

        override fun openAppInfo() {
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
        }

        override fun open(uri: Uri, mimeType: String?) {
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mimeType ?: "*/*").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            runCatching { startActivity(view) }.onFailure { share(uri, mimeType) }
        }

        override fun openLink(url: String) {
            runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE)) }
        }

        override fun share(uri: Uri, mimeType: String?) {
            val send = Intent(Intent.ACTION_SEND).setType(mimeType ?: "*/*").putExtra(Intent.EXTRA_STREAM, uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            startActivity(Intent.createChooser(send, null))
        }
    }
}
