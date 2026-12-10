package com.nyadesk.android.domain.devices

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionTargetTest {
    @Test fun pairingTargetsPreserveCaseAndAcceptLegacyNumericGrouping() {
        assertEquals(ConnectionTarget(TargetInputKind.PAIRING_CODE, "aB1234"), parseTargetInput(" aB1234 "))
        assertEquals(ConnectionTarget(TargetInputKind.PAIRING_CODE, "2a1234"), parseTargetInput("2a1234"))
        assertEquals(ConnectionTarget(TargetInputKind.PAIRING_CODE, "abcdef"), parseTargetInput("abcdef"))
        assertEquals(ConnectionTarget(TargetInputKind.PAIRING_CODE, "123456"), parseTargetInput("123-456"))
        assertEquals("aB1234", formatPairingCode("aB1234"))
        assertEquals("123 456", formatPairingCode("123456"))
    }

    @Test fun nonAsciiAndMalformedCodesAreNotSilentlyChanged() {
        for (invalid in listOf("Ａb1234", "１２３４５６", "ab-cd1", "aB 1234", "aB12.34", "aB12345", "aB123")) {
            assertNull(invalid, parseTargetInput(invalid))
        }
        // Unicode case conversion might otherwise turn a malformed ID into a valid one.
        assertNull(parseTargetInput("ß2345678"))
    }

    @Test fun deviceIdsStayCaseInsensitiveButPairingCodesDoNot() {
        assertEquals(ConnectionTarget(TargetInputKind.DEVICE_ID, "ABCDEFGHJ"), parseTargetInput("abc-def-ghj"))
        assertTrue(sameTarget("ABC DEF GHJ", "abcdefghj"))
        assertTrue(sameTarget("123 456", "123456"))
        assertFalse(sameTarget("aB1234", "ab1234"))
        assertTrue(addFavoriteDevice(emptyList(), "aB1234", "should not be saved").isEmpty())
    }
}
