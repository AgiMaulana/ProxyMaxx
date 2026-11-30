package com.proxymaxx.vpn.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SystemTrustTest {

    @Test
    fun `a system alias with the ProxyMaxx subject is trusted`() {
        assertTrue(
            SystemTrust.isProxyMaxxSystemAlias(
                "system:9a3f1b2c",
                "CN=ProxyMaxx Root CA, O=ProxyMaxx, C=US",
            ),
        )
    }

    @Test
    fun `a user alias is not enough`() {
        // The user store survives a reboot, so counting it would report "ready" for exactly
        // the state that breaks an app with its own network-security-config.
        assertFalse(
            SystemTrust.isProxyMaxxSystemAlias(
                "user:9a3f1b2c",
                "CN=ProxyMaxx Root CA, O=ProxyMaxx, C=US",
            ),
        )
    }

    @Test
    fun `another root CA is not ProxyMaxx`() {
        assertFalse(
            SystemTrust.isProxyMaxxSystemAlias(
                "system:1d2e3f4a",
                "CN=mitmproxy, O=mitmproxy, C=US",
            ),
        )
    }

    @Test
    fun `a missing subject does not match`() {
        assertFalse(SystemTrust.isProxyMaxxSystemAlias("system:9a3f1b2c", null))
    }
}
