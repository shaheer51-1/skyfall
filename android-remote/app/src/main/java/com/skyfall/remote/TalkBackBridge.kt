package com.skyfall.remote

import android.content.Context
import android.os.Bundle
import android.speech.tts.TextToSpeech
import java.util.Locale
import java.util.UUID

class TalkBackBridge(context: Context) {
    private var ready = false
    private val tts: TextToSpeech = TextToSpeech(context.applicationContext) { status ->
        ready = status == TextToSpeech.SUCCESS
        if (ready) {
            tts.language = Locale.getDefault()
        }
    }

    fun speak(message: String, interrupt: Boolean = false) {
        if (!ready || message.isBlank()) return
        val mode = if (interrupt) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
        val params = Bundle().apply {
            putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, 1.0f)
        }
        tts.speak(message, mode, params, UUID.randomUUID().toString())
    }

    fun announce(message: String, interrupt: Boolean = false) {
        if (message.isBlank()) return
        speak(message, interrupt = interrupt)
        SkyfallAccessibilityService.instance?.announce(message)
    }

    fun stop() {
        if (ready) tts.stop()
    }

    fun shutdown() {
        tts.stop()
        tts.shutdown()
    }
}