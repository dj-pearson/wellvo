package net.dailyok.android.data.models

import androidx.compose.runtime.Immutable
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull

@Immutable
@Serializable
data class DailyOKAlert(
    val id: String,
    @SerialName("family_id")
    val familyId: String,
    @SerialName("receiver_id")
    val receiverId: String,
    val type: String,
    val title: String,
    val message: String,
    /** Shape depends on [type] and changes with the server; read it through an accessor. */
    val data: JsonElement? = null,
    @SerialName("is_read")
    val isRead: Boolean,
    @SerialName("created_at")
    val createdAt: String
) {
    /** How far the usual check-in time moved; only on "time_drift" alerts. */
    val driftHours: Double?
        get() = ((data as? JsonObject)?.get("drift_hours") as? JsonPrimitive)?.doubleOrNull
}
