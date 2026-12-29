package com.skyfall.remote

import android.content.Context
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

class TokenStore(private val context: Context) {

private val masterKey: MasterKey by lazy {
    MasterKey.Builder(context)
        .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
        .build()
}

private val prefs by lazy {
    try {
        EncryptedSharedPreferences.create(
            context,
            "skyfall_secure_prefs",
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    } catch (_: Throwable) {
        context.getSharedPreferences("skyfall_fallback_prefs", Context.MODE_PRIVATE)
    }
}

fun saveToken(token: String) {
    prefs.edit().putString(KEY_TOKEN, token).apply()
}

fun getToken(): String? = prefs.getString(KEY_TOKEN, null)

fun clearToken() {
    prefs.edit().clear().apply()
}

fun loadHostUrl(defaultValue: String = ""): String =
    prefs.getString(KEY_HOST_URL, defaultValue) ?: defaultValue

fun loadToken(): String =
    prefs.getString(KEY_TOKEN, "") ?: ""

fun saveSession(hostUrl: String, token: String) {
    prefs.edit()
        .putString(KEY_HOST_URL, hostUrl)
        .putString(KEY_TOKEN, token)
        .apply()
}

companion object {
    private const val KEY_HOST_URL = "host_url"
    private const val KEY_TOKEN = "auth_token"
}
}