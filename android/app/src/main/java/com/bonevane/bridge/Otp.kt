package com.bonevane.bridge

import android.app.Notification

/**
 * Spots sign-in codes in notifications (texts, email, anything else) and works
 * out who they're from, so a computer can show "Google · 482 913" with a Copy
 * button instead of making you read it off the notification.
 *
 * Plain heuristics, no network and no model: a code is a 4–8 digit number near
 * a word like "code", "OTP" or "verification" (in a few languages). The name
 * comes from the message itself when it says ("Your Google verification
 * code…", "[Alipay]", "Uber: …"), else from the sender, else from the app.
 */
object Otp {
    data class Found(val code: String, val from: String)

    /** Words that make a number a code rather than an amount or a date. */
    private val KEYWORDS = listOf(
        "code", "otp", "one-time", "one time", "passcode", "pass code", "verification", "verify",
        "security", "sign in", "sign-in", "signin", "log in", "log-in", "login", "2fa", "two-factor",
        "authentication", "authenticate", "confirm", "pin ", "pin:", "token",
        "código", "codigo", "verificación", "contraseña", "bestätigung", "anmelde", "vérification",
        "验证码", "驗證碼", "校验码", "动态码", "인증", "認証", "確認コード", "کوڈ", "رمز", "कोड", "ओटीपी",
    )

    /** "482913", "482 913", "482-913", "G-482913" (the letters are dropped). */
    private val CANDIDATE = Regex("""(?<![\w+$€£¥₹/.,-])(?:[A-Z]{1,4}-)?(\d{3}[ -]\d{3}|\d{4,8})(?![\d%]|[.,]\d)""")

    /** Messaging apps: the sender line is a phone number or a short ID, so trust the text first. */
    private val SMS_APPS = setOf(
        "com.google.android.apps.messaging", "com.samsung.android.messaging", "com.android.mms",
        "com.android.messaging", "org.thoughtcrime.securesms", "com.textra", "com.truecaller",
    )

    fun find(n: Notification?, pkg: String, appLabel: String, title: String, text: String): Found? {
        val code = codeFromActions(n) ?: codeOf(title, text) ?: return null
        return Found(code, nameFor(pkg, appLabel, title, text))
    }

    /**
     * Google Messages and Gmail add their own "Copy 482913" action to code
     * notifications: when it's there, it is the best answer there is.
     */
    private fun codeFromActions(n: Notification?): String? =
        n?.actions?.firstNotNullOfOrNull { a ->
            Regex("""^\s*copy\s+(\d[\d -]{2,10}\d)\s*$""", RegexOption.IGNORE_CASE)
                .find(a.title?.toString().orEmpty())?.groupValues?.get(1)?.filter { it.isDigit() }
                ?.takeIf { it.length in 4..8 }
        }

    /**
     * The text first: an SMS title is the sender, often a number itself
     * ("40404"), and must not beat the code in the message.
     */
    fun codeOf(title: String, text: String): String? =
        codeIn(text) ?: codeIn(title)?.takeIf { codeIn("$title\n$text") != null }

    fun codeIn(raw: String): String? {
        val lower = raw.lowercase()
        val keywordAt = KEYWORDS.flatMap { k ->
            generateSequence(lower.indexOf(k)) { i -> lower.indexOf(k, i + 1).takeIf { it >= 0 } }
                .takeWhile { it >= 0 }.toList()
        }
        if (keywordAt.isEmpty()) return null
        val candidates = CANDIDATE.findAll(raw).mapNotNull { m ->
            val digits = m.groupValues[1].filter { it.isDigit() }
            if (digits.length !in 4..8) return@mapNotNull null
            // A year in a date ("Dec 3, 2026") is the classic false positive.
            if (digits.length == 4 && digits.toInt() in 1950..2099 &&
                Regex("""(?i)(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s*$""")
                    .containsMatchIn(raw.substring(0, m.range.first))) return@mapNotNull null
            // Part of a longer run of digits and single spaces or dashes: a phone or card number.
            if (digitsInRun(raw, m.range.first, m.range.last) > digits.length) return@mapNotNull null
            val distance = keywordAt.minOf { k -> minOf(Math.abs(k - m.range.first), Math.abs(k - m.range.last)) }
            digits to distance
        }.toList()
        return candidates.minByOrNull { it.second }?.first
    }

    /** Digits in the run around [first]..[last] that only single spaces or dashes break up. */
    private fun digitsInRun(raw: String, first: Int, last: Int): Int {
        fun joins(i: Int) = i in raw.indices && (raw[i].isDigit() ||
            ((raw[i] == ' ' || raw[i] == '-') && i - 1 >= 0 && i + 1 < raw.length && raw[i - 1].isDigit() && raw[i + 1].isDigit()))
        var a = first
        while (joins(a - 1)) a--
        var b = last
        while (joins(b + 1)) b++
        return raw.substring(a, b + 1).count { it.isDigit() }
    }

    // MARK: - Who it's from

    private val NOT_A_NAME = setOf(
        "verification", "security", "login", "log", "sign", "signin", "one", "one-time", "the", "a", "an",
        "your", "this", "otp", "code", "pin", "account", "new", "temporary", "confirmation", "access",
        "authentication", "auth", "2fa", "passcode", "unique", "secret", "single", "use", "my", "is", "for",
    )

    private val NAME = """([A-Z0-9][\w&.'’+-]*(?: [A-Z0-9][\w&.'’+-]*){0,3})"""
    private val TEXT_PATTERNS = listOf(
        // [Alipay] 123456 …   【支付宝】…
        Regex("""^\s*[\[【]([^\]】]{2,24})[\]】]"""),
        // Uber: Your code is 1234
        Regex("""^\s*$NAME\s*:"""),
        // Your Google verification code is …   Your HBL OTP is …
        Regex("""(?i:your|ur)\s+$NAME\s+(?i:(?:verification|security|login|log-in|sign-in|one-time|confirmation|authentication|access|account)\s+)?(?i:code|otp|pin|passcode|password)\b"""),
        // 482913 is your Instagram code
        Regex("""(?i:is your)\s+$NAME\s+(?i:(?:verification|security|login|confirmation)\s+)?(?i:code|otp|pin)"""),
        // code for/to sign in to Discord
        Regex("""(?i:code|otp|pin)\s+(?i:for|from|to sign in to|to log in to|to access|to verify your)\s+$NAME"""),
        // … Do not share. - Netflix
        Regex("""[-–—]\s*$NAME\s*\.?\s*$"""),
    )

    fun nameFor(pkg: String, appLabel: String, title: String, text: String): String {
        val fromText = TEXT_PATTERNS.firstNotNullOfOrNull { p ->
            p.find(text)?.groupValues?.get(1)?.let(::cleanName)
        }
        val fromSender = senderName(title)
        val name = if (pkg in SMS_APPS) fromText ?: fromSender else fromSender ?: fromText
        return name ?: appLabel
    }

    /**
     * The notification title as a sender: "GitHub", "Google <no-reply@…>",
     * "noreply@vercel.com" → "Vercel". Phone numbers and short codes say
     * nothing useful, so they don't count.
     */
    private fun senderName(title: String): String? {
        var t = title.trim().replace(Regex("""\s*<[^>]*>"""), "")
        if (t.isEmpty() || !t.any { it.isLetter() }) return null
        Regex("""^[\w.+-]+@([\w-]+\.)*?([\w-]+)\.[a-z]{2,}$""", RegexOption.IGNORE_CASE).find(t)?.let { m ->
            t = m.groupValues[2]
        }
        // Indian-style sender IDs, "AD-HDFCBK": the part after the dash.
        Regex("""^[A-Z]{2}-([A-Z0-9]{3,9})(?:-[A-Z])?$""").find(t)?.let { t = it.groupValues[1] }
        return cleanName(t)
    }

    private fun cleanName(raw: String): String? {
        val t = raw.trim().trimEnd('.', ',', ':', '!').replace(Regex("""\s+"""), " ")
            .replace(Regex("""(?i)\b(no-?reply|do-?not-?reply|notifications?|accounts?|team|support)\b"""), "").trim()
        if (t.length < 2 || t.length > 32) return null
        if (t.lowercase() in NOT_A_NAME || t.split(' ').all { it.lowercase() in NOT_A_NAME }) return null
        if (t.all { it.isDigit() || it == ' ' || it == '+' }) return null
        // "github" / "GITHUB" read better as "Github"/"GITHUB" left alone; only lift all-lowercase.
        return if (t == t.lowercase()) t.replaceFirstChar { it.uppercase() } else t
    }

    /** What Android puts in place of the text when it hides a code from listeners. */
    fun isRedacted(text: String): Boolean {
        if (text.isBlank()) return false
        val hidden = runCatching {
            val res = android.content.res.Resources.getSystem()
            val id = res.getIdentifier("redacted_notification_message", "string", "android")
            if (id != 0) res.getString(id) else null
        }.getOrNull() ?: "Sensitive notification content hidden"
        return text.trim() == hidden
    }
}
