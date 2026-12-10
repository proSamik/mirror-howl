package io.github.prosamik.mirrorhowl

import android.app.Application
import io.github.prosamik.mirrorhowl.service.MirrorEngine

class MirrorApp : Application() {
    override fun onCreate() {
        super.onCreate()
        MirrorEngine.init(this)
    }
}
