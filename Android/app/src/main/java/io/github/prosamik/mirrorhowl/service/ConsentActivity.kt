package io.github.prosamik.mirrorhowl.service

import android.Manifest
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat

/**
 * An invisible screen for what Android allows only from a visible app: the screen-sharing consent (asked every
 * session) and starting the camera. It closes itself right after.
 */
class ConsentActivity : ComponentActivity() {
    private val projection = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        MirrorEngine.onProjectionResult(result.resultCode, result.data)
        finish()
    }

    private val cameraPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) startCamera() else { MirrorEngine.cameraDenied(); finish() }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        MirrorEngine.init(this)
        if (savedInstanceState != null) return // the request is already on screen
        when (intent.action) {
            ACTION_SHARE -> {
                val mpm = getSystemService(MediaProjectionManager::class.java)
                // The entire screen, never a single app: the Mac mirrors the whole phone.
                val request = if (Build.VERSION.SDK_INT >= 34) mpm.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                else mpm.createScreenCaptureIntent()
                projection.launch(request)
            }
            ACTION_CAMERA -> {
                if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) startCamera()
                else cameraPermission.launch(Manifest.permission.CAMERA)
            }
            else -> finish()
        }
    }

    private fun startCamera() {
        MirrorEngine.startCameraFromForeground()
        // Stay visible a moment so the camera service type is granted while in front.
        window.decorView.postDelayed({ finish() }, 600)
    }

    companion object {
        const val ACTION_SHARE = "io.github.prosamik.mirrorhowl.SHARE_SCREEN"
        const val ACTION_CAMERA = "io.github.prosamik.mirrorhowl.START_CAMERA"
    }
}
