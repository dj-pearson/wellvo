package net.dailyok.android.ui.navigation

data class NotificationContext(
    val type: String,
    val requestId: String? = null,
    val receiverId: String? = null,
    /** Sent to this user as a viewer, so it can't be about someone in their own family. */
    val forViewer: Boolean = false
)
