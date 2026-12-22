package net.dailyok.android.util

import kotlinx.serialization.json.Json
import net.dailyok.android.data.models.DaySchedule
import net.dailyok.android.data.models.ReceiverMode
import net.dailyok.android.data.models.ReceiverSettings
import net.dailyok.android.data.models.ScheduleType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.ZoneId
import java.time.ZonedDateTime

/** The same cases as the iOS currentSlotKey(for:now:calendar:). */
class CheckInSlotsTest {

    private val zone = ZoneId.of("America/Chicago")

    /** 2026-03-16 is a Monday. */
    private fun monday(hour: Int, minute: Int = 0) = ZonedDateTime.of(2026, 3, 16, hour, minute, 0, 0, zone)
    private fun saturday(hour: Int) = monday(hour).plusDays(5)

    private fun settings(
        type: ScheduleType = ScheduleType.Custom,
        custom: DaySchedule? = null,
        checkinTime: String = "09:00:00",
        weekend: String? = null
    ) = ReceiverSettings(
        id = "s", familyMemberId = "m", checkinTime = checkinTime, timezone = "America/Chicago",
        gracePeriodMinutes = 30, reminderIntervalMinutes = 15, escalationEnabled = true, moodTrackingEnabled = true,
        smsEscalationEnabled = false, isActive = true, locationTrackingEnabled = false, geofenceRadiusMeters = 500,
        locationAlertEnabled = false, receiverMode = ReceiverMode.Standard, scheduleType = type,
        weekendCheckinTime = weekend, customSchedule = custom, schedulePaused = false
    )

    private fun windows(vararg times: String) =
        settings(custom = DaySchedule(multiTimes = mapOf("mon" to times.toList())))

    @Test
    fun `the closest window is the one answered`() {
        val s = windows("08:00", "12:00", "20:00")
        assertEquals("08:00", CheckInSlots.currentSlotKey(s, monday(6)))
        assertEquals("08:00", CheckInSlots.currentSlotKey(s, monday(9, 59)))
        assertEquals("12:00", CheckInSlots.currentSlotKey(s, monday(10, 1)))
        assertEquals("20:00", CheckInSlots.currentSlotKey(s, monday(23, 30)))
    }

    @Test
    fun `halfway between two windows is the earlier one`() {
        assertEquals("08:00", CheckInSlots.currentSlotKey(windows("12:00", "08:00"), monday(10)))
    }

    @Test
    fun `a day with one window has no slot`() {
        assertNull(CheckInSlots.currentSlotKey(settings(ScheduleType.Daily), monday(9)))
        assertNull(CheckInSlots.currentSlotKey(settings(ScheduleType.WeekdayWeekend, weekend = "10:00"), saturday(9)))
        assertNull(CheckInSlots.currentSlotKey(windows("08:00"), monday(9)))
        assertNull(CheckInSlots.currentSlotKey(settings(custom = DaySchedule(mon = "08:00")), monday(9)))
    }

    @Test
    fun `a day with nothing scheduled has no slot`() {
        assertNull(CheckInSlots.currentSlotKey(windows("08:00", "20:00"), saturday(9)))
        assertNull(CheckInSlots.currentSlotKey(settings(custom = null), monday(9)))
    }

    @Test
    fun `the key matches to_char HH24 MI whatever the stored spelling`() {
        assertEquals("08:00", CheckInSlots.currentSlotKey(windows("08:00:00", "20:00:00"), monday(8)))
    }

    @Test
    fun `an unreadable time is skipped`() {
        assertEquals("20:00", CheckInSlots.currentSlotKey(windows("25:00", "20:00", "noon"), monday(8)))
        assertNull(CheckInSlots.currentSlotKey(windows("noon", "dusk"), monday(8)))
    }

    @Test
    fun `several windows on a day replace its single time`() {
        val schedule = DaySchedule(mon = "07:00", tue = "07:30", multiTimes = mapOf("mon" to listOf("20:00", "08:00"), "tue" to emptyList()))
        assertEquals(listOf("08:00", "20:00"), schedule.timesForDay("mon"))
        assertEquals(listOf("07:30"), schedule.timesForDay("tue"))
        assertEquals(emptyList<String>(), schedule.timesForDay("wed"))
    }

    @Test
    fun `multiTimes is read from the custom_schedule column`() {
        val schedule = Json { ignoreUnknownKeys = true }
            .decodeFromString<DaySchedule>("""{"mon":"08:00","multiTimes":{"mon":["08:00","20:00"]}}""")
        assertEquals("20:00", CheckInSlots.currentSlotKey(settings(custom = schedule), monday(19)))
    }
}
