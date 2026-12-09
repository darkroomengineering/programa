package com.darkroom.programa.store

import android.content.Context
import android.content.SharedPreferences
import android.util.Base64
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import com.darkroom.programa.transport.CompanionIssue
import com.darkroom.programa.transport.IrohCompanionClient
import java.security.SecureRandom

interface KeystoreStorage {
    fun getBytes(key: String): ByteArray?
    fun setBytes(key: String, value: ByteArray)
    fun remove(key: String)
    fun getOrCreateIdentity(): ByteArray
    fun getBoolean(key: String, defaultValue: Boolean): Boolean
    fun setBoolean(key: String, value: Boolean)
}

class EncryptedCompanionKeystore(context: Context) : KeystoreStorage {
    private val prefs: SharedPreferences by lazy {
        try {
            val masterKey = MasterKey.Builder(context.applicationContext)
                .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
                .build()
            EncryptedSharedPreferences.create(
                context.applicationContext,
                PREFS_NAME,
                masterKey,
                EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
                EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
            )
        } catch (e: Exception) {
            throw CompanionIssue.Credential
        }
    }

    override fun getBytes(key: String): ByteArray? {
        val encoded = try {
            prefs.getString(key, null)
        } catch (_: Exception) {
            throw CompanionIssue.Credential
        } ?: return null
        return try {
            Base64.decode(encoded, Base64.NO_WRAP)
        } catch (_: Exception) {
            throw CompanionIssue.Credential
        }
    }

    override fun setBytes(key: String, value: ByteArray) {
        val encoded = Base64.encodeToString(value, Base64.NO_WRAP)
        val ok = try {
            prefs.edit().putString(key, encoded).commit()
        } catch (_: Exception) {
            throw CompanionIssue.Credential
        }
        if (!ok) throw CompanionIssue.Credential
    }

    override fun remove(key: String) {
        val ok = try {
            prefs.edit().remove(key).commit()
        } catch (_: Exception) {
            throw CompanionIssue.Credential
        }
        if (!ok) throw CompanionIssue.Credential
    }

    override fun getOrCreateIdentity(): ByteArray {
        val existing = getBytes(IrohCompanionClient.KEY_IROH_IDENTITY)
        if (existing != null) {
            if (existing.size != IDENTITY_BYTES) throw CompanionIssue.Credential
            return existing
        }
        val secret = ByteArray(IDENTITY_BYTES)
        SecureRandom().nextBytes(secret)
        setBytes(IrohCompanionClient.KEY_IROH_IDENTITY, secret)
        return secret
    }

    override fun getBoolean(key: String, defaultValue: Boolean): Boolean = try {
        prefs.getBoolean(key, defaultValue)
    } catch (_: Exception) {
        defaultValue
    }

    override fun setBoolean(key: String, value: Boolean) {
        runCatching { prefs.edit().putBoolean(key, value).apply() }
    }

    companion object {
        private const val PREFS_NAME = "programa_companion_keystore"
        private const val IDENTITY_BYTES = 32
    }
}

class InMemoryKeystoreStorage : KeystoreStorage {
    private val bytesMap = mutableMapOf<String, ByteArray>()
    private val boolMap = mutableMapOf<String, Boolean>()

    override fun getBytes(key: String): ByteArray? = bytesMap[key]?.copyOf()

    override fun setBytes(key: String, value: ByteArray) {
        bytesMap[key] = value.copyOf()
    }

    override fun remove(key: String) {
        bytesMap.remove(key)
    }

    override fun getOrCreateIdentity(): ByteArray {
        val existing = bytesMap[IrohCompanionClient.KEY_IROH_IDENTITY]
        if (existing != null) {
            if (existing.size != 32) throw CompanionIssue.Credential
            return existing.copyOf()
        }
        val secret = ByteArray(32)
        SecureRandom().nextBytes(secret)
        bytesMap[IrohCompanionClient.KEY_IROH_IDENTITY] = secret
        return secret.copyOf()
    }

    override fun getBoolean(key: String, defaultValue: Boolean): Boolean =
        boolMap[key] ?: defaultValue

    override fun setBoolean(key: String, value: Boolean) {
        boolMap[key] = value
    }
}
