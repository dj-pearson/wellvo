package net.dailyok.android.util

import net.dailyok.android.data.models.DaySchedule
import net.dailyok.android.data.models.ReceiverSettings
import net.dailyok.android.data.models.ScheduleType
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZonedDateTime
import kotlin.math.abs

/**
 * Which scheduled window a check-in answers. Mirrors `scheduledTimes` and
 * `currentSlotKey` in ReceiverViewModel.swift. The key has to equal what
 * dispatch_scheduled_checkins() writes to checkin_requests.slot_key: "HH:mm" on a
 * day with several windows, nothing on a day with one.
 */
object CheckInSlots {

    fun dayKey(date: LocalDate): String = DaySchedule.allDays[date.dayOfWeek.value - 1]

    /** Every time scheduled on [date], ascending. Empty when the day has none. */
    fun scheduledTimes(settings: ReceiverSettings, date: LocalDate): List<String> {
        val day = dayKey(date)
        return when (settings.scheduleType) {
            ScheduleType.Daily -> listOf(settings.checkinTime)
            ScheduleType.WeekdayWeekend -> listOf(
                if (day in DaySchedule.weekend) settings.weekendCheckinTime ?: settings.checkinTime
                else settings.checkinTime
            )
            ScheduleType.Custom ->
                settings.customSchedule?.timesForDay(day) ?: listOf(settings.checkinTime)
        }
    }

    /**
     * The window closest to [now], or null when today has at most one. Null keeps
     * the one-check-in-a-day matching the server has always used.
     */
    fun currentSlotKey(settings: ReceiverSettings, now: ZonedDateTime = ZonedDateTime.now()): String? {
        val times = scheduledTimes(settings, now.toLocalDate())
        if (times.size <= 1) return null
        val nowMinutes = now.hour * 60 + now.minute
        return times.mapNotNull(::parseTime)
            .minByOrNull { abs(it.hour * 60 + it.minute - nowMinutes) }
            ?.let { "%02d:%02d".format(java.util.Locale.ROOT, it.hour, it.minute) }
    }

    /** "HH:mm" or "HH:mm:ss"; Postgres sends a TIME column with seconds. */
    fun parseTime(raw: String): LocalTime? {
        val parts = raw.split(":")
        if (parts.size < 2) return null
        val hour = parts[0].toIntOrNull()?.takeIf { it in 0..23 } ?: return null
        val minute = parts[1].toIntOrNull()?.takeIf { it in 0..59 } ?: return null
        return LocalTime.of(hour, minute)
    }
}
