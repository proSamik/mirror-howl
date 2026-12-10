package io.github.prosamik.mirrorhowl.protocol

/** File names from the Mac, cleaned the same way the Mac and iOS apps do (MirrorKit FileNames). */
object FileNames {
    /** One safe name: no folders, no hidden files, no control characters, at most about 200 bytes. */
    fun sanitize(name: String): String {
        val last = name.split('/', '\\').lastOrNull { it.isNotEmpty() } ?: ""
        var cleaned = last.filter { it.code >= 0x20 && it != ':' }.trim()
        cleaned = cleaned.trimStart('.')
        if (cleaned.isEmpty()) cleaned = "File"
        if (cleaned.encodeToByteArray().size > 200) {
            val dot = cleaned.lastIndexOf('.')
            val ext = if (dot > 0) cleaned.substring(dot + 1) else ""
            val base = (if (dot > 0) cleaned.substring(0, dot) else cleaned).take(150)
            cleaned = if (ext.isEmpty()) base else "$base.$ext"
        }
        return cleaned
    }

    /** `name`, or "name 2.ext", "name 3.ext" when taken, so nothing is overwritten. */
    fun unique(name: String, exists: (String) -> Boolean): String {
        val safe = sanitize(name)
        if (!exists(safe)) return safe
        val dot = safe.lastIndexOf('.')
        val base = if (dot > 0) safe.substring(0, dot) else safe
        val ext = if (dot > 0) safe.substring(dot) else ""
        var n = 2
        while (exists("$base $n$ext")) n++
        return "$base $n$ext"
    }
}
