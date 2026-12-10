package io.github.prosamik.mirrorhowl.service

import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLExt
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.Matrix
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Draws frames from [inputSurface] (the camera, or the screen's VirtualDisplay) into the encoder's input surface on the
 * GPU, turned by [rotationDegrees] and mirrored when [flip]. It can draw the last picture again: some hardware encoders
 * (the realme narzo N53's Unisoc) ignore KEY_REPEAT_PREVIOUS_FRAME_AFTER and send nothing while the screen is still,
 * so a keyframe the Mac asks for would wait for the next change.
 */
class SurfaceRenderer(name: String) {
    private val thread = HandlerThread("$name-gl").apply { start() }
    val handler = Handler(thread.looper)
    private lateinit var eglDisplay: EGLDisplay
    private lateinit var eglContext: EGLContext
    private lateinit var eglConfig: EGLConfig
    private var pbuffer: EGLSurface = EGL14.EGL_NO_SURFACE
    private var output: EGLSurface = EGL14.EGL_NO_SURFACE
    private var outW = 0
    private var outH = 0
    private var program = 0
    private var texture = 0
    private val st = FloatArray(16)
    private val mvp = FloatArray(16)
    @Volatile var rotationDegrees = 0
    /** Mirror left to right before turning (undoes the front camera's mirrored preview transform). */
    @Volatile var flip = false
    lateinit var surfaceTexture: SurfaceTexture
        private set
    lateinit var inputSurface: Surface
        private set

    init {
        runSync { setUp() }
    }

    private fun runSync(block: () -> Unit) {
        if (android.os.Looper.myLooper() == thread.looper) { block(); return } // already on the GL thread
        val latch = java.util.concurrent.CountDownLatch(1)
        handler.post { try { block() } finally { latch.countDown() } }
        latch.await()
    }

    private fun setUp() {
        eglDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        val version = IntArray(2)
        EGL14.eglInitialize(eglDisplay, version, 0, version, 1)
        val attribs = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
            EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
            EGLExt.EGL_RECORDABLE_ANDROID, 1, // the encoder can take these buffers
            EGL14.EGL_SURFACE_TYPE, EGL14.EGL_WINDOW_BIT or EGL14.EGL_PBUFFER_BIT,
            EGL14.EGL_NONE,
        )
        val configs = arrayOfNulls<EGLConfig>(1)
        val count = IntArray(1)
        EGL14.eglChooseConfig(eglDisplay, attribs, 0, configs, 0, 1, count, 0)
        eglConfig = configs[0] ?: error("No EGL config for the camera")
        eglContext = EGL14.eglCreateContext(eglDisplay, eglConfig, EGL14.EGL_NO_CONTEXT, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        pbuffer = EGL14.eglCreatePbufferSurface(eglDisplay, eglConfig, intArrayOf(EGL14.EGL_WIDTH, 1, EGL14.EGL_HEIGHT, 1, EGL14.EGL_NONE), 0)
        EGL14.eglMakeCurrent(eglDisplay, pbuffer, pbuffer, eglContext)
        program = buildProgram()
        val tex = IntArray(1)
        GLES20.glGenTextures(1, tex, 0)
        texture = tex[0]
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        surfaceTexture = SurfaceTexture(texture)
        surfaceTexture.setOnFrameAvailableListener({ draw() }, handler)
        inputSurface = Surface(surfaceTexture)
    }

    /** Where frames go: the encoder's input surface at its size, or null to stop drawing. */
    fun setOutput(surface: Surface?, width: Int, height: Int) = runSync {
        if (output != EGL14.EGL_NO_SURFACE) {
            EGL14.eglMakeCurrent(eglDisplay, pbuffer, pbuffer, eglContext)
            EGL14.eglDestroySurface(eglDisplay, output)
            output = EGL14.EGL_NO_SURFACE
        }
        if (surface != null) {
            output = EGL14.eglCreateWindowSurface(eglDisplay, eglConfig, surface, intArrayOf(EGL14.EGL_NONE), 0)
            outW = width
            outH = height
        }
    }

    private var hasImage = false
    private var lastRenderNanos = 0L
    private var repeatEveryMs = 0L
    private val repeater = object : Runnable {
        override fun run() {
            if (repeatEveryMs <= 0) return
            if (System.nanoTime() - lastRenderNanos >= repeatEveryMs * 1_000_000) render()
            handler.postDelayed(this, repeatEveryMs / 2)
        }
    }

    /** Draws the last picture again whenever none came for [intervalMs] (0: never), so a still screen keeps a frame rate. */
    fun repeatLastFrame(intervalMs: Long) = handler.post {
        repeatEveryMs = intervalMs
        handler.removeCallbacks(repeater)
        if (intervalMs > 0) handler.post(repeater)
    }

    /** Draws the last picture again now (a keyframe request is answered without waiting for a change). */
    fun redraw() = handler.post { render() }

    private fun draw() {
        surfaceTexture.updateTexImage()
        hasImage = true
        render()
    }

    private fun render() {
        if (!hasImage || output == EGL14.EGL_NO_SURFACE) return
        lastRenderNanos = System.nanoTime()
        surfaceTexture.getTransformMatrix(st)
        EGL14.eglMakeCurrent(eglDisplay, output, output, eglContext)
        GLES20.glViewport(0, 0, outW, outH)
        GLES20.glUseProgram(program)
        // Turn the picture clockwise by rotationDegrees (GL's y points up, so the angle is negative).
        Matrix.setRotateM(mvp, 0, -rotationDegrees.toFloat(), 0f, 0f, 1f)
        if (flip) Matrix.scaleM(mvp, 0, -1f, 1f, 1f) // applied before the turn
        GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(program, "uMvp"), 1, false, mvp, 0)
        GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(program, "uSt"), 1, false, st, 0)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, texture)
        val pos = GLES20.glGetAttribLocation(program, "aPos")
        val tex = GLES20.glGetAttribLocation(program, "aTex")
        GLES20.glEnableVertexAttribArray(pos)
        GLES20.glVertexAttribPointer(pos, 2, GLES20.GL_FLOAT, false, 0, QUAD)
        GLES20.glEnableVertexAttribArray(tex)
        GLES20.glVertexAttribPointer(tex, 2, GLES20.GL_FLOAT, false, 0, TEX)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        // The capture time on the monotonic clock becomes the frame's pts.
        EGLExt.eglPresentationTimeANDROID(eglDisplay, output, lastRenderNanos)
        EGL14.eglSwapBuffers(eglDisplay, output)
    }

    fun release() {
        runSync {
            repeatEveryMs = 0
            handler.removeCallbacks(repeater)
            if (output != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(eglDisplay, output)
            EGL14.eglDestroySurface(eglDisplay, pbuffer)
            surfaceTexture.release()
            inputSurface.release()
            GLES20.glDeleteProgram(program)
            EGL14.eglMakeCurrent(eglDisplay, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
            EGL14.eglDestroyContext(eglDisplay, eglContext)
            EGL14.eglTerminate(eglDisplay)
        }
        thread.quitSafely()
    }

    private fun buildProgram(): Int {
        fun shader(type: Int, src: String) = GLES20.glCreateShader(type).also { GLES20.glShaderSource(it, src); GLES20.glCompileShader(it) }
        val p = GLES20.glCreateProgram()
        GLES20.glAttachShader(p, shader(GLES20.GL_VERTEX_SHADER, VERTEX))
        GLES20.glAttachShader(p, shader(GLES20.GL_FRAGMENT_SHADER, FRAGMENT))
        GLES20.glLinkProgram(p)
        return p
    }

    private companion object {
        const val VERTEX = """
            attribute vec4 aPos;
            attribute vec4 aTex;
            uniform mat4 uMvp;
            uniform mat4 uSt;
            varying vec2 vTex;
            void main() {
                gl_Position = uMvp * aPos;
                vTex = (uSt * aTex).xy;
            }
        """
        const val FRAGMENT = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float;
            varying vec2 vTex;
            uniform samplerExternalOES sTex;
            void main() { gl_FragColor = texture2D(sTex, vTex); }
        """

        fun floats(vararg v: Float) = ByteBuffer.allocateDirect(v.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer().apply { put(v); position(0) }

        val QUAD = floats(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
        val TEX = floats(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f)
    }
}
