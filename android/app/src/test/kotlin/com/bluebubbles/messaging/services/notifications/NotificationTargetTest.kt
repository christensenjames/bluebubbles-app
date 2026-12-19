package com.bluebubbles.messaging.services.notifications

import com.bluebubbles.messaging.Constants
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationTargetTest {
    @Test
    fun chatMatchesOnlyItsMessageNotification() {
        val chat = NotificationTarget(1)
        assertFalse(chat.matches(Constants.foregroundServiceNotificationId, null) { null })
        assertFalse(chat.matches(1, Constants.newFaceTimeNotificationTag) { null })
        assertFalse(chat.matches(2, Constants.newMessageNotificationTag) { "B" })
        assertTrue(chat.matches(1, Constants.newMessageNotificationTag) { "B" })
    }

    @Test
    fun faceTimeMatchesItsOwnTag() {
        val call = NotificationTarget(1, Constants.newFaceTimeNotificationTag)
        assertTrue(call.matches(1, Constants.newFaceTimeNotificationTag) { null })
    }

    @Test
    fun likeRequiresTheSameMessage() {
        val like = NotificationTarget(1, Constants.newMessageNotificationTag, "A")
        assertTrue(like.matches(1, Constants.newMessageNotificationTag) { "A" })
        assertFalse(like.matches(1, Constants.newMessageNotificationTag) { "B" })
        assertFalse(like.matches(1, Constants.newMessageNotificationTag) { null })
    }
}
