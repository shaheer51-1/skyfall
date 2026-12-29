package com.skyfall.remote

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent

class SkyfallAccessibilityService : AccessibilityService() {

override fun onServiceConnected() {
    super.onServiceConnected()
    instance = this
}

override fun onAccessibilityEvent(event: AccessibilityEvent?) {
    event ?: return
    lastEventListener?.invoke(event)
}

override fun onInterrupt() {
    // Required override for AccessibilityService
}

override fun onDestroy() {
    if (instance === this) {
        instance = null
    }
    super.onDestroy()
}

fun announce(message: String) {
    if (message.isBlank()) return
    val event = AccessibilityEvent.obtain().apply {
        eventType = AccessibilityEvent.TYPE_ANNOUNCEMENT
        className = javaClass.name
        packageName = applicationContext.packageName
        text.add(message)
    }
    lastEventListener?.invoke(event)
}

fun triggerGlobalAction(action: Int): Boolean {
    return performGlobalAction(action)
}

companion object {
    @Volatile
    var instance: SkyfallAccessibilityService? = null
        private set

    @Volatile
    var lastEventListener: ((AccessibilityEvent) -> Unit)? = null
}
}