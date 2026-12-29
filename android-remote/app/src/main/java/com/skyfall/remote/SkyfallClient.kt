package com.skyfall.remote

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.concurrent.TimeUnit

sealed interface AgentEvent {
    data class ConnectionChanged(val connected: Boolean, val detail: String) : AgentEvent
    data class TalkBack(val message: String, val interrupt: Boolean) : AgentEvent
    data class NeedsConfirmation(val action: String) : AgentEvent
    data class Result(val status: String) : AgentEvent
}

class SkyfallClient(
    private val scope: CoroutineScope,
    private val onEvent: (AgentEvent) -> Unit
) {
    private val http = OkHttpClient.Builder()
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(20, TimeUnit.SECONDS)
        .build()

    private var socket: WebSocket? = null

    suspend fun requestPairCode(baseUrl: String): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val req = Request.Builder()
                .url("${baseUrl.trimEnd('/')}/pair/start")
                .post("{}".toRequestBody("application/json".toMediaType()))
                .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) error("Pair start failed: ${resp.code}")
                val json = JSONObject(resp.body?.string().orEmpty())
                json.optString("hint", "Check Windows console/tray for 6-digit code")
            }
        }
    }

    suspend fun verifyPairCode(
        baseUrl: String,
        code: String,
        deviceName: String
    ): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val bodyJson = JSONObject()
                .put("code", code.trim())
                .put("device_name", deviceName.trim().ifEmpty { "Android Remote" })
            val req = Request.Builder()
                .url("${baseUrl.trimEnd('/')}/pair/verify")
                .post(bodyJson.toString().toRequestBody("application/json".toMediaType()))
                .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) error("Pair verify failed: ${resp.code}")
                val json = JSONObject(resp.body?.string().orEmpty())
                json.getString("session_token")
            }
        }
    }

    fun connect(baseUrl: String, token: String) {
        disconnect()
        val wsUrl = baseUrl.trimEnd('/')
            .replace("https://", "wss://")
            .replace("http://", "ws://") + "/ws?token=$token"

        val request = Request.Builder().url(wsUrl).build()
        socket = http.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(true, "Connected"))
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                val json = runCatching { JSONObject(text) }.getOrNull() ?: return
                val event = when (json.optString("type")) {
                    "talkback" -> AgentEvent.TalkBack(
                        message = json.optString("message"),
                        interrupt = json.optBoolean("interrupt", false)
                    )
                    "needs_confirmation" -> AgentEvent.NeedsConfirmation(
                        action = json.optString("action", "risky action")
                    )
                    "result" -> AgentEvent.Result(
                        status = json.optString("status", "done")
                    )
                    else -> return
                }
                scope.launch(Dispatchers.Main) { onEvent(event) }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(false, "Closed ($code)"))
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(false, t.message ?: "Socket error"))
                }
            }
        })
    }

    fun sendAction(type: String, x: Int = 0, y: Int = 0, text: String = "", risky: Boolean = false) {
        val payload = JSONObject()
            .put("type", type)
            .put("x", x)
            .put("y", y)
            .put("text", text)
            .put("risky", risky)
        sendJson(JSONObject().put("type", "action").put("payload", payload))
    }

    fun sendGoal(goal: String, dryRun: Boolean = true) {
        val payload = JSONObject()
            .put("goal", goal)
            .put("dry_run", dryRun)
        sendJson(JSONObject().put("type", "goal").put("payload", payload))
    }

    fun sendConfirm() = sendJson(JSONObject().put("type", "confirm"))

    fun sendStop() = sendJson(JSONObject().put("type", "stop"))

    fun disconnect() {
        socket?.close(1000, "User disconnect")
        socket = null
    }

    private fun sendJson(obj: JSONObject) {
        socket?.send(obj.toString())
    }
}