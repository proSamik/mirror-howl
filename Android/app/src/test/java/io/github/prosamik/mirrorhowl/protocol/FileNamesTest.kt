package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Test

class FileNamesTest {
    @Test
    fun namesAreCleaned() {
        assertEquals("photo.png", FileNames.sanitize("../../photo.png"))
        assertEquals("evil", FileNames.sanitize("a\\b\\..evil"))
        assertEquals("File", FileNames.sanitize("..."))
        assertEquals("ab.txt", FileNames.sanitize("a\u0001b:.txt".replace(":", "")))
        assertEquals(154, FileNames.sanitize("x".repeat(300) + ".png").length)
    }

    @Test
    fun nothingIsOverwritten() {
        val taken = setOf("photo.png", "photo 2.png")
        assertEquals("photo 3.png", FileNames.unique("photo.png") { it in taken })
        assertEquals("notes", FileNames.unique("notes") { false })
        assertEquals("notes 2", FileNames.unique("notes") { it == "notes" })
    }

    @Test
    fun numberedPickerItemsGetADatedName() {
        val utc = java.util.TimeZone.getTimeZone("UTC")
        assertEquals("Photo 2026-12-12 10.25.33.png", FileNames.dated("Photo", 1_797_071_133_000, "png", utc))
        assertEquals("Video 2026-12-12 10.25.33", FileNames.dated("Video", 1_797_071_133_000, null, utc))
    }
}
