package com.bonevane.bridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Real-world shaped code messages: which code, and who it's from. */
class OtpTest {
    private val sms = "com.google.android.apps.messaging"
    private val gmail = "com.google.android.gm"

    private fun check(pkg: String, title: String, text: String, code: String?, from: String?) {
        assertEquals("code in: $text", code, Otp.codeOf(title, text))
        if (from != null) assertEquals("name for: $text", from, Otp.nameFor(pkg, "Messages", title, text))
    }

    @Test fun google() = check(sms, "22000", "G-482913 is your Google verification code.", "482913", "Google")
    @Test fun yourBrandCode() = check(sms, "8558", "Your HBL OTP is 7731. Do not share it with anyone.", "7731", "HBL")
    @Test fun instagram() = check(sms, "32665", "123 456 is your Instagram code. Don't share it.", "123456", "Instagram")
    @Test fun bracketBrand() = check(sms, "106", "[Alipay] Your verification code is 552901, valid for 5 minutes.", "552901", "Alipay")
    @Test fun colonBrand() = check(sms, "+1 555 0100", "Uber: Your code is 4821. Never share this code.", "4821", "Uber")
    @Test fun trailingSignature() = check(sms, "+92 300 1234567", "Use 908172 to log in to your account. - Daraz", "908172", "Daraz")
    @Test fun codeFor() = check(sms, "40404", "Your code for Discord: 661204", "661204", "Discord")
    @Test fun indianSender() = check(sms, "AD-HDFCBK", "OTP 349201 for txn of Rs 1,500.00 at AMAZON. Valid 3 mins.", "349201", "HDFCBK")
    @Test fun emailSender() = check(gmail, "GitHub", "[GitHub] Please verify your device. Verification code: 829104", "829104", "GitHub")
    @Test fun emailAddressSender() = check(gmail, "noreply@vercel.com", "Your Vercel sign-in code is 220871", "220871", "Vercel")

    @Test fun amountIsNotACode() = assertNull(Otp.codeIn("You paid Rs 5000 to Ali. Balance 12,340."))
    @Test fun noKeywordNoCode() = assertNull(Otp.codeIn("Meet at 1430 near gate 7"))
    @Test fun dateYearSkipped() = assertEquals("771203", Otp.codeIn("Dec 3, 2026: your security code is 771203"))
    @Test fun phoneNumberSkipped() = assertNull(Otp.codeIn("Call us on 0800 123 4567 to verify your account"))
}
