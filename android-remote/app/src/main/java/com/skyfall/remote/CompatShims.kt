package com.skyfall.remote

import android.content.Context
import android.os.Bundle
import android.view.accessibility.AccessibilityEvent

private const val SKYFALL_PREFS = "skyfall_remote_prefs"
private const val KEY_HOST_URL = "host_url"
private const val KEY_TOKEN = "auth_token"

private fun appContext(store: TokenStore): Context {
    return try {
        val field = TokenStore::class.java.declaredFields.firstOrNull {
            Context::class.java.isAssignableFrom(it.type)
        }
        field?.isAccessible = true
        (field?.get(store) as? Context)
            ?: SkyfallAccessibilityService.instance?.applicationContext
            ?: throw IllegalStateException("Context unavailable for TokenStore")
    } catch (_: Throwable) {
        SkyfallAccessibilityService.instance?.applicationContext
            ?: throw IllegalStateException("Context unavailable for TokenStore")
    }
}

fun TokenStore.loadHostUrl(defaultValue: String = ""): String {
    val prefs = appContext(this).getSharedPreferences(SKYFALL_PREFS, Context.MODE_PRIVATE)
    return prefs.getString(KEY_HOST_URL, defaultValue) ?: defaultValue
}

fun TokenStore.loadToken(): String {
    val prefs = appContext(this).getSharedPreferences(SKYFALL_PREFS, Context.MODE_PRIVATE)
    return prefs.getString(KEY_TOKEN, "") ?: this.getToken().orEmpty()
}

fun TokenStore.saveSession(hostUrl: String, token: String) {
    val ctx = appContext(this)
    ctx.getSharedPreferences(SKYFALL_PREFS, Context.MODE_PRIVATE)
        .edit()
        .putString(KEY_HOST_URL, hostUrl)
        .putString(KEY_TOKEN, token)
        .apply()
    this.saveToken(token)
}

fun SkyfallAccessibilityService.announce(message: String) {
    val event = AccessibilityEvent.obtain().apply {
        eventType = AccessibilityEvent.TYPE_ANNOUNCEMENT
        className = javaClass.name
        packageName = applicationContext.packageName
        text.add(message)
    }
    SkyfallAccessibilityService.lastEventListener?.invoke(event)
    try {
        val root = rootInActiveWindow
        root?.performAction(android.view.accessibility.AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS)
        root?.recycle()
    } catch (_: Throwable) {
        // Ignore if active window is unavailable
    }
}

fun Any.announce(message: String) {
    if (this is SkyfallAccessibilityService) {
        this.announce(message)
        return
    }
    val service = SkyfallAccessibilityService.instance ?: return
    service.announce(message)
    val extras = Bundle().apply { putString("message", message) }
    service.lastEventListener?.let { listener ->
        val ev = AccessibilityEvent.obtain(AccessibilityEvent.TYPE_ANNOUNCEMENT).apply {
            text.add(message)
            parcelableData = extras
        }
        listener.invoke(ev)
    }
}