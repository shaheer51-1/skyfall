package com.skyfall.remote

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

class SkyfallAccessibilityService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() = Unit

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    fun announce(message: String) {
        val root: AccessibilityNodeInfo? = rootInActiveWindow
        if (root != null) {
            val event = AccessibilityEvent.obtain(AccessibilityEvent.TYPE_ANNOUNCEMENT).apply {
                text.add(message)
                className = javaClass.name
                packageName = packageName
            }
            sendAccessibilityEvent(event)
            root.recycle()
        }
    }

    companion object {
        @Volatile
        var instance: SkyfallAccessibilityService? = null
            private set
    }
}