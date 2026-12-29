package com.skyfall.remote

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

class TokenStore(context: Context) {

    private val prefs: SharedPreferences by lazy {
        val masterKey = MasterKey.Builder(context)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()

        EncryptedSharedPreferences.create(
            context,
            PREFS_NAME,
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    }

    fun saveToken(token: String) {
        prefs.edit().putString(KEY_PAIR_TOKEN, token).apply()
    }

    fun getToken(): String? = prefs.getString(KEY_PAIR_TOKEN, null)

    fun clearToken() {
        prefs.edit().remove(KEY_PAIR_TOKEN).apply()
    }

    companion object {
        private const val PREFS_NAME = "skyfall_secure_tokens"
        private const val KEY_PAIR_TOKEN = "pair_token"
    }
}