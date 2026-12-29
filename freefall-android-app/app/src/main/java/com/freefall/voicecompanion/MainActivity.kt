package com.freefall.voicecompanion

import android.content.Intent
import android.os.Bundle
import android.speech.RecognizerIntent
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AppCompatActivity
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.IOException
import java.util.Locale
import kotlin.concurrent.thread

class MainActivity : AppCompatActivity() {
    private val client = OkHttpClient()
    private lateinit var hostInput: EditText
    private lateinit var tokenInput: EditText
    private lateinit var statusText: TextView

    private val speechLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
        if (res.resultCode == RESULT_OK) {
            val spoken = res.data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)?.firstOrNull() ?: return@registerForActivityResult
            val (cmd, target) = CommandMapper.fromTranscript(spoken)
            sendCommand(cmd, target, spoken)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)
        hostInput = findViewById(R.id.hostInput)
        tokenInput = findViewById(R.id.tokenInput)
        statusText = findViewById(R.id.statusText)
        val prefs = getSharedPreferences("freefall_prefs", MODE_PRIVATE)
        hostInput.setText(prefs.getString("host", ""))
        tokenInput.setText(prefs.getString("token", ""))

        findViewById<Button>(R.id.testButton).setOnClickListener { savePrefs(); testHealth() }
        findViewById<Button>(R.id.talkButton).setOnClickListener {
            savePrefs()
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault())
            }
            speechLauncher.launch(intent)
        }
    }

    private fun savePrefs() {
        getSharedPreferences("freefall_prefs", MODE_PRIVATE).edit()
            .putString("host", hostInput.text.toString().trim().trimEnd('/'))
            .putString("token", tokenInput.text.toString().trim()).apply()
    }

    private fun testHealth() {
        val host = hostInput.text.toString().trim().trimEnd('/')
        if (host.isEmpty()) { statusText.text = "Enter PC URL"; return }
        thread {
            try {
                client.newCall(Request.Builder().url("$host/v1/health").get().build()).execute().use { r ->
                    runOnUiThread { statusText.text = if (r.isSuccessful) "Connected (HTTP ${r.code})" else "HTTP ${r.code}" }
                }
            } catch (e: IOException) { runOnUiThread { statusText.text = "Unreachable: ${e.message}" } }
        }
    }

    private fun sendCommand(cmd: String, target: String?, transcript: String) {
        val host = hostInput.text.toString().trim().trimEnd('/')
        val token = tokenInput.text.toString().trim()
        val body = JSONObject().put("command", cmd).put("target", target ?: JSONObject.NULL).put("transcript", transcript).toString()
        thread {
            try {
                val req = Request.Builder().url("$host/v1/command").addHeader("Authorization", "Bearer $token")
                    .post(body.toRequestBody("application/json".toMediaType())).build()
                client.newCall(req).execute().use { r ->
                    runOnUiThread { statusText.text = "Sent [$cmd] -> HTTP ${r.code}" }
                }
            } catch (e: IOException) { runOnUiThread { statusText.text = "Failed: ${e.message}" } }
        }
    }
}

object CommandMapper {
    fun fromTranscript(text: String): Pair<String, String?> {
        val l = text.lowercase(Locale.ROOT).trim()
        return when {
            l.startsWith("stop") || l.contains("cancel") -> "stop" to null
            l.startsWith("status") -> "status" to null
            l.startsWith("confirm") || l.startsWith("approve") -> "confirm" to null
            l.startsWith("open ") -> "open_app" to l.removePrefix("open ").trim()
            l.startsWith("click ") -> "click" to l.removePrefix("click ").trim()
            l.startsWith("type ") -> "type_text" to l.removePrefix("type ").trim()
            l.startsWith("scroll ") -> "scroll" to l.removePrefix("scroll ").trim()
            else -> "type_text" to text
        }
    }
}
