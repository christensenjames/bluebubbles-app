package com.bluebubbles.messaging.services.system

import android.content.Context
import androidx.core.content.pm.ShortcutManagerCompat
import com.bluebubbles.messaging.models.MethodCallHandlerImpl
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class RemoveShareTargetsHandler : MethodCallHandlerImpl() {
    companion object {
        const val tag = "remove-share-targets"
    }

    override fun handleMethodCall(call: MethodCall, result: MethodChannel.Result, context: Context) {
        val guids = call.argument<List<String>>("guids")
        // Android can cache a conversation after it drops out of the dynamic list.
        val ids = guids ?: ShortcutManagerCompat.getShortcuts(
            context, ShortcutManagerCompat.FLAG_MATCH_DYNAMIC or ShortcutManagerCompat.FLAG_MATCH_CACHED
        ).map { it.id }
        if (guids == null) {
            ShortcutManagerCompat.removeAllDynamicShortcuts(context)
        } else {
            ShortcutManagerCompat.removeDynamicShortcuts(context, guids)
        }
        if (ids.isNotEmpty()) ShortcutManagerCompat.removeLongLivedShortcuts(context, ids)
        result.success(null)
    }
}
