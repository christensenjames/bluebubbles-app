package com.bluebubbles.messaging.services.notifications

import com.bluebubbles.messaging.Constants

internal class NotificationTarget(val id: Int, tag: String? = null, private val messageGuid: String? = null) {
    val tag = tag ?: Constants.newMessageNotificationTag

    inline fun matches(id: Int, tag: String?, currentMessage: () -> String?): Boolean =
        this.id == id && this.tag == tag && (messageGuid == null || messageGuid == currentMessage())
}
