package net.dailyok.android.data

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Check-ins queued by version 1 survive the update. Runs on plain SQLite: the
 * migration SQL is the same under SQLCipher, whose native library has no JVM build.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class OfflineQueueMigrationTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val name = "migration-test.db"
    private var room: DailyOKDatabase? = null

    @Before
    fun createVersion1() {
        val file = context.getDatabasePath(name).apply { parentFile?.mkdirs() }
        SQLiteDatabase.openOrCreateDatabase(file, null).use { db ->
            db.execSQL(
                "CREATE TABLE `offline_checkins` (`id` TEXT NOT NULL, `family_id` TEXT NOT NULL, " +
                    "`receiver_id` TEXT NOT NULL, `mood` TEXT, `source` TEXT NOT NULL, " +
                    "`created_at` INTEGER NOT NULL, `synced` INTEGER NOT NULL, PRIMARY KEY(`id`))"
            )
            db.execSQL("INSERT INTO offline_checkins VALUES ('old', 'f1', 'r1', 'happy', 'app', 1000, 0)")
            db.version = 1
        }
    }

    @After
    fun close() {
        room?.close()
        context.deleteDatabase(name)
    }

    @Test
    fun `a row queued before the update is kept with a null slot`() = runBlocking {
        // No destructive fallback here: a missing or wrong migration throws, and
        // Room checks the migrated table against the entity as it opens.
        val db = Room.databaseBuilder(context, DailyOKDatabase::class.java, name)
            .addMigrations(*DailyOKDatabase.MIGRATIONS).build().also { room = it }
        val dao = db.offlineCheckInDao()

        assertEquals(listOf(OfflineCheckIn("old", "f1", "r1", "happy", "app", 1000, false, null)), dao.getUnsynced())
        assertEquals(2, db.openHelper.readableDatabase.version)

        dao.insert(OfflineCheckIn("new", "f1", "r1", null, "app", 2000, false, "20:00"))
        assertEquals(listOf(null, "20:00"), dao.getUnsynced().map { it.slotKey })
    }

    @Test
    fun `the migration only adds a nullable column`() {
        val db = SQLiteDatabase.openDatabase(context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE)
        db.use {
            val helper = androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory().create(
                androidx.sqlite.db.SupportSQLiteOpenHelper.Configuration.builder(context).name(name)
                    .callback(object : androidx.sqlite.db.SupportSQLiteOpenHelper.Callback(1) {
                        override fun onCreate(db: androidx.sqlite.db.SupportSQLiteDatabase) = Unit
                        override fun onUpgrade(db: androidx.sqlite.db.SupportSQLiteDatabase, o: Int, n: Int) = Unit
                    }).build()
            )
            DailyOKDatabase.MIGRATION_1_2.migrate(helper.writableDatabase)
            helper.writableDatabase.query("SELECT * FROM offline_checkins").use { row ->
                row.moveToFirst()
                assertEquals(1, row.count)
                assertNull(row.getString(row.getColumnIndexOrThrow("slot_key")))
                assertEquals("happy", row.getString(row.getColumnIndexOrThrow("mood")))
            }
            helper.close()
        }
    }
}
