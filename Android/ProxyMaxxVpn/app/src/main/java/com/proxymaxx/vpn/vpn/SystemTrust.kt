package com.proxymaxx.vpn.vpn

import android.util.Log
import java.security.KeyStore
import java.security.cert.X509Certificate

/**
 * Whether this device's **system** trust store carries a ProxyMaxx root CA.
 *
 * The installer writes the CA to a tmpfs over `/system/etc/security/cacerts` and bind-mounts
 * that into app mount namespaces, so a reboot clears it. The tunnel, unlike the CA, reconnects
 * on its own: intercepting TLS after that fails every handshake with "Trust anchor for
 * certification path not found", which surfaces as no internet in every app rather than as a
 * certificate problem.
 *
 * The user store is deliberately not counted. It survives a reboot, but an app that ships its
 * own network-security-config only accepts the system store, so trusting the user copy here
 * would report "ready" for exactly the state that breaks.
 */
object SystemTrust {

    const val PROXYMAXX_ROOT_COMMON_NAME = "ProxyMaxx Root CA"

    /** `AndroidCAStore` aliases are `system:<hash>` and `user:<hash>`. */
    private const val SYSTEM_STORE_TYPE = "AndroidCAStore"
    private const val SYSTEM_ALIAS_PREFIX = "system:"
    private const val TAG = "ProxyMaxxSystemTrust"

    enum class State {
        /** The system store holds a ProxyMaxx CA: interception will validate. */
        PRESENT,

        /** The store was read and has no ProxyMaxx CA: interception would fail everywhere. */
        MISSING,

        /** The store could not be read. Never treated as missing, so a probe failure cannot
         * block a device that is fine. */
        UNKNOWN,
    }

    fun systemRootState(): State = try {
        val store = KeyStore.getInstance(SYSTEM_STORE_TYPE).apply { load(null) }
        val aliases = store.aliases()
        var state = State.MISSING
        while (aliases.hasMoreElements()) {
            val alias = aliases.nextElement()
            val subjectName = (store.getCertificate(alias) as? X509Certificate)
                ?.subjectX500Principal
                ?.name
            if (isProxyMaxxSystemAlias(alias, subjectName)) {
                state = State.PRESENT
                break
            }
        }
        state
    } catch (error: Exception) {
        Log.w(TAG, "could not read the system trust store: ${error.message}")
        State.UNKNOWN
    }

    /** Split out so the rule is testable without a device trust store. */
    internal fun isProxyMaxxSystemAlias(alias: String, subjectName: String?): Boolean =
        alias.startsWith(SYSTEM_ALIAS_PREFIX) &&
            subjectName?.contains("CN=$PROXYMAXX_ROOT_COMMON_NAME") == true
}
