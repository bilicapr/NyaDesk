package com.nyadesk.android.domain.appearance

import org.junit.Assert.*
import org.junit.Test

class ThemeModeTest {
    @Test fun respectsExplicitChoiceAndFallsBackToSystem() {
        assertEquals(ThemeMode.SYSTEM, ThemeMode.fromStored(null))
        assertEquals(ThemeMode.SYSTEM, ThemeMode.fromStored("obsolete"))
        assertEquals(ThemeMode.DARK, ThemeMode.fromStored("DARK"))
        assertFalse(ThemeMode.SYSTEM.isDark(false))
        assertTrue(ThemeMode.SYSTEM.isDark(true))
        assertFalse(ThemeMode.LIGHT.isDark(true))
        assertTrue(ThemeMode.DARK.isDark(false))
    }
}
