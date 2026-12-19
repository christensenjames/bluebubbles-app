package com.bluebubbles.messaging.services.notifications

import com.bluebubbles.messaging.Constants

fun main() {
    val chat = NotificationTarget(1)
    check(!chat.matches(Constants.foregroundServiceNotificationId, null) { null })
    check(!chat.matches(1, Constants.newFaceTimeNotificationTag) { null })
    check(!chat.matches(2, Constants.newMessageNotificationTag) { "B" })
    check(chat.matches(1, Constants.newMessageNotificationTag) { "B" })
    check(NotificationTarget(1, Constants.newFaceTimeNotificationTag).matches(1, Constants.newFaceTimeNotificationTag) { null })

    val like = NotificationTarget(1, Constants.newMessageNotificationTag, "A")
    check(like.matches(1, Constants.newMessageNotificationTag) { "A" })
    check(!like.matches(1, Constants.newMessageNotificationTag) { "B" })
    check(!like.matches(1, Constants.newMessageNotificationTag) { null })
}
