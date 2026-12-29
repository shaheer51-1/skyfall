package com.skyfall.remote

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

class TokenStore(context: Context) {
    private val prefs: SharedPreferences by lazy {
        val appContext = context.applicationContext
        val masterKey = MasterKey.Builder(appContext)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()

        EncryptedSharedPreferences.create(
            appContext,
            PREFS_NAME,
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_GCM,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    }

    fun saveSession(hostUrl: String, token: String) {
        prefs.edit()
            .putString(KEY_HOST_URL, hostUrl.trim())
            .putString(KEY_SESSION_TOKEN, token.trim())
            .apply()
    }

    fun loadHostUrl(defaultUrl: String = "[http://192.168.1.50:8765](http://192.168.1.50:8765)"): String =
        prefs.getString(KEY_HOST_URL, defaultUrl) ?: defaultUrl

    fun loadToken(): String = prefs.getString(KEY_SESSION_TOKEN, "") ?: ""

    fun clearSession() {
        prefs.edit().remove(KEY_SESSION_TOKEN).apply()
    }

    private companion object {
        const val PREFS_NAME = "skyfall_secure_prefs"
        const val KEY_HOST_URL = "host_url"
        const val KEY_SESSION_TOKEN = "session_token"
    }
}