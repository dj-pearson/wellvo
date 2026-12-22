package net.dailyok.android.data

import androidx.room.Database
import androidx.room.RoomDatabase
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase

@Database(entities = [OfflineCheckIn::class], version = 2)
abstract class DailyOKDatabase : RoomDatabase() {
    abstract fun offlineCheckInDao(): OfflineCheckInDao

    companion object {
        /**
         * TOP-008: the window a queued check-in answers. Rows queued before the
         * update keep null, which the server treats as a day-level check-in.
         */
        val MIGRATION_1_2 = object : Migration(1, 2) {
            override fun migrate(db: SupportSQLiteDatabase) {
                db.execSQL("ALTER TABLE offline_checkins ADD COLUMN slot_key TEXT")
            }
        }

        /** A version bump without an entry here deletes check-ins still waiting to be sent. */
        val MIGRATIONS = arrayOf<Migration>(MIGRATION_1_2)
    }
}
