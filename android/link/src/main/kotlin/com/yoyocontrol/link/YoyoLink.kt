package com.yoyocontrol.link

import android.content.Context

/**
 * The library's one setup call on Android: `YoyoLink.init(context)` before the first endpoint (in
 * `Application.onCreate`, say). The network stack asks Android for the system's DNS servers and the interfaces'
 * details through JNI and needs the app's [Context] for it; without it binding an endpoint aborts the process.
 * Everything else is the generated API in this package (`bindEndpoint`, `LinkEndpoint`, `LinkSession`, …).
 */
object YoyoLink {
    init {
        // the same libuu_link_ffi.so the generated bindings open through JNA: loaded once more by the runtime so
        // that `initContext` below binds to it
        System.loadLibrary("uu_link_ffi")
    }

    /** Hands the application's context to the native side (once; later calls do nothing). */
    fun init(context: Context) {
        initContext(context.applicationContext ?: context)
    }

    @JvmStatic
    private external fun initContext(context: Context)
}
