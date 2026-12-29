package com.skyfall.remote

import android.Manifest
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private lateinit var talkBack: TalkBackBridge

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        talkBack = TalkBackBridge(this)

        setContent {
            MaterialTheme {
                SkyfallRemoteScreen(
                    talkBack = talkBack,
                    onOpenAccessibilitySettings = {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    }
                )
            }
        }
    }

    override fun onDestroy() {
        talkBack.shutdown()
        super.onDestroy()
    }
}

@Composable
private fun SkyfallRemoteScreen(
    talkBack: TalkBackBridge,
    onOpenAccessibilitySettings: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val tokenStore = remember { TokenStore(context) }

    var hostUrl by remember { mutableStateOf("[http://192.168.1.50:8765](http://192.168.1.50:8765)") }
    var pairCode by remember { mutableStateOf("") }
    var sessionToken by remember { mutableStateOf("") }
    var status by remember { mutableStateOf("Disconnected") }
    var pendingRisky by remember { mutableStateOf<String?>(null) }
    var commandText by remember { mutableStateOf("") }
    var isListening by remember { mutableStateOf(false) }
    val logs = remember { mutableStateListOf<String>() }

    val client = remember {
        SkyfallClient(scope) { event ->
            when (event) {
                is AgentEvent.ConnectionChanged -> {
                    status = event.detail
                    logs.add(0, "Socket: ${event.detail}")
                }
                is AgentEvent.TalkBack -> {
                    logs.add(0, "TB: ${event.message}")
                    talkBack.announce(event.message, interrupt = event.interrupt)
                }
                is AgentEvent.NeedsConfirmation -> {
                    pendingRisky = event.action
                    val msg = "Confirm ${event.action}?"
                    logs.add(0, msg)
                    talkBack.announce(msg, interrupt = true)
                }
                is AgentEvent.Result -> logs.add(0, "Result: ${event.status}")
            }
        }
    }

    val voiceController = remember {
        VoiceCommandController(context, talkBack) { outcome ->
            when (outcome) {
                is VoiceOutcome.Listening -> isListening = outcome.active
                is VoiceOutcome.Error -> {
                    logs.add(0, "Voice: ${outcome.message}")
                    talkBack.announce(outcome.message, interrupt = false)
                }
                is VoiceOutcome.Transcript -> {
                    val clean = outcome.text.trim()
                    logs.add(0, "Heard: \"$clean\"")
                    when (clean.lowercase()) {
                        "stop", "abort", "cancel" -> {
                            pendingRisky = null
                            talkBack.stop()
                            client.sendStop()
                        }
                        "confirm", "yes", "proceed" -> {
                            if (pendingRisky != null) {
                                client.sendConfirm()
                                pendingRisky = null
                            } else {
                                talkBack.announce("Nothing waiting for confirmation.", interrupt = false)
                            }
                        }
                        else -> client.sendGoal(goal = clean, dryRun = true)
                    }
                }
            }
        }
    }

    val micPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) voiceController.startListening()
        else logs.add(0, "Voice: Microphone permission denied")
    }

    LaunchedEffect(Unit) {
        val savedHost = tokenStore.loadHostUrl(hostUrl)
        val savedToken = tokenStore.loadToken()
        hostUrl = savedHost
        if (savedToken.isNotBlank()) {
            sessionToken = savedToken
            client.connect(savedHost, savedToken)
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            voiceController.destroy()
            client.disconnect()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        Text(
            text = "Status: $status",
            style = MaterialTheme.typography.titleMedium,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
        )

        OutlinedTextField(
            value = hostUrl,
            onValueChange = { hostUrl = it },
            label = { Text("Windows Agent URL") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = {
                scope.launch {
                    client.requestPairCode(hostUrl)
                        .onSuccess { hint -> logs.add(0, hint) }
                        .onFailure { err -> logs.add(0, "Pair start error: ${err.message}") }
                }
            }) { Text("Request Code") }

            OutlinedButton(onClick = onOpenAccessibilitySettings) {
                Text("TalkBack Service")
            }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(
                value = pairCode,
                onValueChange = { pairCode = it },
                label = { Text("6-Digit Code") },
                singleLine = true,
                modifier = Modifier.weight(1f)
            )
            Button(onClick = {
                scope.launch {
                    val name = "${Build.MANUFACTURER} ${Build.MODEL}"
                    client.verifyPairCode(hostUrl, pairCode, name)
                        .onSuccess { token ->
                            sessionToken = token
                            tokenStore.saveSession(hostUrl, token)
                            client.connect(hostUrl, token)
                        }
                        .onFailure { err -> logs.add(0, "Verify failed: ${err.message}") }
                }
            }) { Text("Pair & Connect") }
        }

        if (pendingRisky != null) {
            Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(12.dp),
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text("Confirm ${pendingRisky}?", modifier = Modifier.weight(1f))
                    Button(onClick = {
                        client.sendConfirm()
                        pendingRisky = null
                    }) { Text("Confirm") }
                }
            }
        }

        OutlinedTextField(
            value = commandText,
            onValueChange = { commandText = it },
            label = { Text("Goal or text for Windows") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(
                enabled = sessionToken.isNotBlank(),
                onClick = {
                    client.sendGoal(goal = commandText, dryRun = true)
                    commandText = ""
                }
            ) { Text("Run Goal") }

            OutlinedButton(
                enabled = sessionToken.isNotBlank(),
                onClick = {
                    if (isListening) voiceController.stopListening()
                    else micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
                }
            ) { Text(if (isListening) "Listening..." else "Mic") }

            Button(
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                onClick = {
                    pendingRisky = null
                    talkBack.stop()
                    client.sendStop()
                }
            ) { Text("STOP") }
        }

        HorizontalDivider()

        LazyColumn(modifier = Modifier.fillMaxSize()) {
            items(logs) { line ->
                Text(text = line, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(vertical = 2.dp))
            }
        }
    }
}