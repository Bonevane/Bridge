package com.bonevane.bridge

import org.junit.Assert.assertEquals
import org.junit.Test

class AppScreensTest {
    private val list = """
        RootTask id=1 bounds=[0,0][960,2142] displayId=0 userId=0
          taskId=2: com.launcher/com.launcher.Home bounds=[0,0][960,2142] userId=0 visible=true
        RootTask id=11447 bounds=[0,0][960,2142] displayId=0 userId=0
          taskId=11447: com.chat/com.chat.Home bounds=[0,0][960,2142] userId=0 visible=false
        RootTask id=11500 bounds=[0,0][720,1280] displayId=79 userId=0
          taskId=11500: com.clock/com.clock.Main bounds=[0,0][720,1280] userId=0 visible=true
    """

    @Test fun findsTheScreenAnAppIsOn() {
        assertEquals(setOf(0), AppScreens.parseDisplays(list, "com.chat"))
        assertEquals(setOf(79), AppScreens.parseDisplays(list, "com.clock"))
        assertEquals(emptySet<Int>(), AppScreens.parseDisplays(list, "com.cha"))
    }
}
