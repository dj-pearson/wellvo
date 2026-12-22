package net.dailyok.android.data

import kotlinx.serialization.json.Json
import net.dailyok.android.data.models.DailyOKAlert
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DailyOKAlertTest {

    private val json = Json { ignoreUnknownKeys = true }

    private fun row(id: String, data: String) = """{"id":"$id","family_id":"f","receiver_id":"r","type":"t",
        "title":"T","message":"M","data":$data,"is_read":false,"created_at":"2026-01-01T00:00:00Z"}"""

    @Test
    fun `no alert's data can blank the list`() {
        val shapes = listOf(
            // What process-checkin-response stores with an urgent alert.
            """{"checkin_id":"c","latitude":null,"distance_from_home_meters":12.5,"kid_response_type":"sos","reached":true}""",
            """{"drift_hours":2.5}""", """{"nested":{"a":[1,"b",null]}}""", "{}", "null", "[]", "\"text\"", "7", "true"
        )

        val alerts = json.decodeFromString<List<DailyOKAlert>>(
            shapes.mapIndexed { i, data -> row("$i", data) }.joinToString(",", "[", "]")
        )

        assertEquals(shapes.indices.map { "$it" }, alerts.map { it.id })
        assertEquals(listOf(null, 2.5) + List(7) { null }, alerts.map { it.driftHours })
    }

    @Test
    fun `drift hours that aren't a number are not shown`() {
        assertNull(json.decodeFromString<DailyOKAlert>(row("1", """{"drift_hours":{"a":1}}""")).driftHours)
        assertNull(json.decodeFromString<DailyOKAlert>(row("1", """{"drift_hours":null}""")).driftHours)
    }
}
