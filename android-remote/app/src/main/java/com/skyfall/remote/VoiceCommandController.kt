package com.skyfall.remote

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import java.util.Locale

sealed interface VoiceOutcome {
    data class Listening(val active: Boolean) : VoiceOutcome
    data class Transcript(val text: String) : VoiceOutcome
    data class Error(val message: String) : VoiceOutcome
}

class VoiceCommandController(
    private val context: Context,
    private val talkBack: TalkBackBridge,
    private val onOutcome: (VoiceOutcome) -> Unit
) {
    private var recognizer: SpeechRecognizer? = null

    fun isAvailable(): Boolean = SpeechRecognizer.isRecognitionAvailable(context)

    fun startListening(languageTag: String = Locale.getDefault().toLanguageTag()) {
        if (!isAvailable()) {
            onOutcome(VoiceOutcome.Error("Speech recognizer unavailable on this device"))
            return
        }

        talkBack.stop()
        destroyRecognizer()

        val sr = SpeechRecognizer.createSpeechRecognizer(context).apply {
            setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {
                    onOutcome(VoiceOutcome.Listening(true))
                }

                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit

                override fun onEndOfSpeech() {
                    onOutcome(VoiceOutcome.Listening(false))
                }

                override fun onError(error: Int) {
                    onOutcome(VoiceOutcome.Listening(false))
                    onOutcome(VoiceOutcome.Error(errorCodeToMessage(error)))
                }

                override fun onResults(results: Bundle?) {
                    onOutcome(VoiceOutcome.Listening(false))
                    val matches = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    val top = matches?.firstOrNull()?.trim().orEmpty()
                    if (top.isNotEmpty()) {
                        onOutcome(VoiceOutcome.Transcript(top))
                    } else {
                        onOutcome(VoiceOutcome.Error("No speech detected"))
                    }
                }

                override fun onPartialResults(partialResults: Bundle?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit
            })
        }

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, languageTag)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        }

        recognizer = sr
        sr.startListening(intent)
    }

    fun stopListening() {
        recognizer?.stopListening()
        onOutcome(VoiceOutcome.Listening(false))
    }

    fun destroy() {
        destroyRecognizer()
    }

    private fun destroyRecognizer() {
        recognizer?.destroy()
        recognizer = null
    }

    private fun errorCodeToMessage(code: Int): String = when (code) {
        SpeechRecognizer.ERROR_AUDIO -> "Audio recording error"
        SpeechRecognizer.ERROR_CLIENT -> "Client recognition error"
        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Microphone permission required"
        SpeechRecognizer.ERROR_NETWORK -> "Network error during recognition"
        SpeechRecognizer.ERROR_NO_MATCH -> "Didn't catch that"
        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "Recognizer busy"
        SpeechRecognizer.ERROR_SERVER -> "Speech server error"
        SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "Listening timed out"
        else -> "Recognition error ($code)"
    }
}