package com.bonevane.bridge

/**
 * Computers allow file names that Android's shared storage refuses ("Notes: a?.txt")
 * or that are too long for it. Such a file arrives under the nearest name that works.
 */
internal object SafeName {
    /** Android's limit is 255 bytes; this leaves room for " (12)". */
    private const val MAX_BYTES = 240

    /** One name, without folders. */
    fun of(name: String): String {
        val clean = name.map { if (it < ' ' || it == '\u007f' || it in ":*?\"<>|\\") '_' else it }.joinToString("")
        if (clean.toByteArray().size <= MAX_BYTES) return clean
        val ext = clean.substringAfterLast('.', "").takeIf { it.isNotEmpty() && it.length <= 10 }?.let { ".$it" }.orEmpty()
        val room = MAX_BYTES - ext.toByteArray().size
        val stem = StringBuilder()
        var used = 0
        // By whole characters, so an emoji is never cut in half.
        for (c in clean.removeSuffix(ext).codePoints().toArray()) {
            val text = String(Character.toChars(c))
            used += text.toByteArray().size
            if (used > room) break
            stem.append(text)
        }
        return "$stem$ext"
    }

    /** "Trip: 1/a?.jpg": each part by itself. */
    fun ofPath(path: String) = path.split('/').joinToString("/") { of(it) }
}
