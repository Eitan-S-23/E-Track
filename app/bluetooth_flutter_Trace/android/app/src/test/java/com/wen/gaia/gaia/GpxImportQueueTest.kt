package com.wen.gaia.gaia

import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream

/** Real private SQLite database, with only the external grant/stream substituted. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GpxImportQueueTest {
    private lateinit var app: Context
    private lateinit var queue: GpxImportQueue
    private val source = Source()

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        queue = GpxImportQueue(app, source)
    }

    @After fun close() = queue.close()

    private fun reopen() {
        queue.close()
        queue = GpxImportQueue(app, source)
    }

    private fun item() = GpxDelivery(
        GpxDelivery.newId(), "share", "onNewIntent", Uri.parse("content://source/42"),
        Intent.FLAG_GRANT_READ_URI_PERMISSION, "application/octet-stream"
    )

    private fun failWith(code: String, body: () -> Unit) {
        assertEquals(code, assertThrows(GpxImportError::class.java) { body() }.code)
    }

    private fun head() = checkNotNull(queue.next())

    private fun coldStart(epoch: String) {
        queue.close()
        queue = GpxImportQueue(app, source, epoch)
    }

    private fun drain(id: String): ByteArray {
        val out = ByteArrayOutputStream()
        while (true) {
            val chunk = queue.read(id, out.size()) ?: break
            assertTrue(chunk.size in 1..GpxImportQueue.CHUNK_BYTES)
            out.write(chunk)
        }
        return out.toByteArray()
    }

    @Test fun oneFifoWithDurableIdsAndIndependentSharesOfTheSameBytes() {
        val first = item()
        val second = item()
        val a = first.deliveryId
        val b = second.deliveryId
        assertTrue(a.matches(Regex("[0-9a-f]{32}")))
        assertNotEquals(a, b)
        queue.enqueue(first)
        queue.enqueue(first)
        queue.enqueue(second)
        assertEquals(2, source.described)
        reopen()
        assertEquals(a, head()["deliveryId"])
        assertEquals("READY", head()["status"])
        assertFalse(head().containsKey("uri"))
        assertNull(head()["documentId"])
        assertNull(head()["authority"])
        failWith("ERR_NOT_HEAD") { queue.read(b, 0) }
        failWith("ERR_NOT_HEAD") { queue.ack(b, "ABORTED", "ERR_CANCELLED") }
        failWith("ERR_NOT_COMPLETE") { queue.ack(a, "COMMITTED", null) }
        assertEquals(0, source.opened)

        source.step = 3
        val prefix = checkNotNull(queue.read(a, 0))
        failWith("ERR_OFFSET") { queue.read(a, 0) }
        failWith("ERR_OFFSET") { queue.read(a, 4) }
        assertEquals("READING", head()["status"])
        val out = ByteArrayOutputStream()
        out.write(prefix)
        while (true) out.write(queue.read(a, out.size()) ?: break)
        assertArrayEquals(source.bytes, out.toByteArray())
        assertEquals(1, source.closed)
        assertEquals("EOF", head()["status"])
        assertEquals(source.bytes.size.toLong(), head()["byteLength"])
        val receipt = queue.ack(a, "COMMITTED", null)
        assertEquals(true, receipt["acknowledged"])
        reopen()
        queue.enqueue(first)
        assertEquals(receipt, queue.ack(a, "COMMITTED", null))
        assertEquals(receipt, queue.receipt(a))
        failWith("ERR_RECEIPT_CONFLICT") { queue.ack(a, "REJECTED", "ERR_INVALID_COORD") }
        assertEquals(b, head()["deliveryId"])
        assertArrayEquals(source.bytes, drain(b))
        queue.ack(b, "COMMITTED", null)
        assertNull(queue.next())
        assertEquals(2, source.opened)
        assertEquals(2, source.closed)
    }

    @Test fun processLossDuringCopyAbortsAndNeverSplicesANewStream() {
        val delivery = item()
        val id = delivery.deliveryId
        queue.enqueue(delivery)
        source.step = 1
        assertEquals(1, queue.read(id, 0)!!.size)
        reopen()
        queue.enqueue(delivery)
        repeat(2) {
            assertEquals(id, head()["deliveryId"])
            assertEquals("ABORTED", head()["status"])
            assertEquals("ERR_INTAKE_INTERRUPTED", head()["reason"])
            failWith("ERR_INTAKE_INTERRUPTED") { queue.read(id, 0) }
            reopen()
        }
        assertEquals(1, source.opened)
        assertEquals(1, source.closed)
        queue.ack(id, "ABORTED", "ERR_INTAKE_INTERRUPTED")
        assertNull(queue.next())
    }

    @Test fun eofReconcilesWithoutReopeningOrTrustingALaterGrant() {
        source.persistent = true
        val delivery = item().copy(intakeChannel = "picker", callback = "onActivityResult")
        queue.enqueue(delivery)
        val id = delivery.deliveryId
        assertEquals("source", head()["authority"])
        assertEquals("docs:42", head()["documentId"])
        assertArrayEquals(source.bytes, drain(id))
        source.revoked = true
        repeat(2) {
            reopen()
            assertEquals("EOF", head()["status"])
            assertEquals(false, head()["acknowledged"])
            failWith("ERR_NOT_READABLE") { queue.read(id, 0) }
        }
        queue.ack(id, "COMMITTED", null)
        reopen()
        assertNull(queue.next())
        assertEquals("COMMITTED", queue.receipt(id)!!["status"])
        assertEquals(1, source.opened)
        assertEquals(1, source.described)
    }

    @Test fun previousProcessOfferSurvivesReopenAndNegativeReceiptLoss() {
        for (atEof in listOf(false, true)) {
            val a = item()
            val b = item()
            val id = a.deliveryId
            val reason = "ERR_INTAKE_UNBOUND"
            val first = GpxDelivery.newId()
            val second = GpxDelivery.newId()
            coldStart(first)
            queue.enqueue(a)
            queue.enqueue(b)
            assertEquals(false, head()["canReview"])
            if (atEof) assertArrayEquals(source.bytes, drain(id))
            coldStart(first) // Same process, different helper.
            assertEquals(false, head()["canReview"])
            failWith("ERR_NOT_INTERRUPTED") { queue.ack(id, "ABORTED", reason, first) }
            val opened = source.opened
            coldStart(second)
            repeat(2) {
                val previous = head()
                assertEquals(if (atEof) "EOF" else "READY", previous["status"])
                assertEquals(second, previous["processEpoch"])
                assertEquals(true, previous["canReview"])
                assertEquals(false, previous["acknowledged"])
            }
            failWith("ERR_NOT_INTERRUPTED") { queue.ack(id, "ABORTED", reason) }
            failWith("ERR_NOT_INTERRUPTED") { queue.ack(id, "ABORTED", reason, first) }
            failWith("ERR_NOT_INTERRUPTED") { queue.ack(id, "REJECTED", reason, second) }
            failWith("ERR_NOT_HEAD") { queue.ack(b.deliveryId, "ABORTED", reason, second) }
            val ack = queue.ack(id, "ABORTED", reason, second)
            assertEquals("ABORTED", ack["status"])
            assertEquals(false, ack["canReview"])
            assertEquals(true, ack["acknowledged"])
            coldStart(second)
            assertEquals(ack, queue.receipt(id))
            assertEquals(ack, queue.ack(id, "ABORTED", reason, second))
            assertEquals(opened, source.opened)
            assertEquals(b.deliveryId, head()["deliveryId"])
            assertEquals(false, head()["canReview"])
            assertArrayEquals(source.bytes, drain(b.deliveryId))
            queue.ack(b.deliveryId, "COMMITTED", null)
            assertNull(queue.next())
        }
    }

    @Test fun aPreviousOfferCannotAbortAnActiveReader() {
        val id = item().also { queue.enqueue(it) }.deliveryId
        val epoch = GpxDelivery.newId()
        assertEquals(false, head()["canReview"])
        coldStart(epoch)
        assertEquals(true, head()["canReview"])
        assertArrayEquals(source.bytes, queue.read(id, 0))
        assertEquals(false, head()["canReview"])
        failWith("ERR_NOT_INTERRUPTED") {
            queue.ack(id, "ABORTED", "ERR_INTAKE_UNBOUND", epoch)
        }
        assertEquals(0, source.closed)
        assertNull(queue.read(id, source.bytes.size))
        queue.ack(id, "COMMITTED", null)
        assertEquals(1, source.closed)
    }

    @Test fun v1UpgradePreservesOldReceiptAndCannotManufactureAnEofOwner() {
        queue.close()
        val a = item().deliveryId
        val b = item().deliveryId
        val path = File(app.noBackupFilesDir, "gpx-inbox.db")
        SQLiteDatabase.openOrCreateDatabase(path, null).use { old ->
            old.execSQL("""
                CREATE TABLE deliveries (
                  seq INTEGER PRIMARY KEY, deliveryId TEXT NOT NULL UNIQUE,
                  intakeChannel TEXT NOT NULL, callback TEXT NOT NULL,
                  receivedAtUtcMs INTEGER NOT NULL, mimeType TEXT, uri TEXT,
                  flags INTEGER NOT NULL, displayFileName TEXT, byteLength INTEGER,
                  authority TEXT, documentId TEXT, status TEXT NOT NULL, reason TEXT,
                  acknowledged INTEGER NOT NULL DEFAULT 0
                )
            """.trimIndent())
            old.execSQL("CREATE INDEX delivery_fifo ON deliveries(acknowledged,seq)")
            old.execSQL("""
                INSERT INTO deliveries(deliveryId,intakeChannel,callback,receivedAtUtcMs,
                    flags,byteLength,status,acknowledged)
                VALUES (?, 'share','onNewIntent',1,1,13,'COMMITTED',1),
                       (?, 'view','onCreate',2,1,91,'EOF',0)
            """.trimIndent(), arrayOf(a, b))
            old.version = 1
        }
        val epoch = GpxDelivery.newId()
        coldStart(epoch)
        assertEquals(2, queue.writableDatabase.version)
        assertEquals(true, queue.receipt(a)!!["acknowledged"])
        assertEquals("COMMITTED", queue.receipt(a)!!["status"])
        assertEquals(b, head()["deliveryId"])
        assertEquals(91L, head()["byteLength"])
        assertEquals(false, head()["canReview"])
        failWith("ERR_NOT_INTERRUPTED") {
            queue.ack(b, "ABORTED", "ERR_INTAKE_UNBOUND", epoch)
        }
        assertEquals(0, source.opened)
        assertEquals("EOF", head()["status"])
    }

    @Test fun revocationBeforeOpenAndDuringReadAreNotEof() {
        val first = item()
        source.revoked = true
        queue.enqueue(first)
        expectFailure(first.deliveryId, "ERR_PERMISSION_LOST")
        assertEquals(0, source.opened)
        source.revoked = false
        val second = item()
        queue.enqueue(second)
        source.step = 1
        val id = second.deliveryId
        assertEquals(1, queue.read(id, 0)!!.size)
        source.revokeOnRead = true
        failWith("ERR_PERMISSION_LOST") { queue.read(id, 1) }
        expectFailure(id, "ERR_PERMISSION_LOST")
        assertEquals(1, source.closed)
    }

    @Test fun declaredTruncationReadFailureAndCloseFailurePersistAgainstOriginalId() {
        for (scenario in listOf("short", "extra", "io", "close", "zero")) {
            val delivery = item()
            source.size = when (scenario) {
                "short" -> source.bytes.size + 1L
                "extra" -> source.bytes.size - 1L
                else -> null
            }
            source.readError = scenario == "io"
            source.closeError = scenario == "close"
            source.step = if (scenario == "zero") 0 else Int.MAX_VALUE
            queue.enqueue(delivery)
            val reason = if (source.size == null) "ERR_INTAKE_INCOMPLETE" else "ERR_LENGTH_MISMATCH"
            failWith(reason) { drain(delivery.deliveryId) }
            expectFailure(delivery.deliveryId, reason)
            assertEquals(source.opened, source.closed)
        }
    }

    private fun expectFailure(id: String, code: String, status: String = "ABORTED") {
        reopen()
        assertEquals(id, head()["deliveryId"])
        assertEquals(code, head()["reason"])
        assertEquals(status, head()["status"])
        failWith("ERR_RECEIPT_CONFLICT") { queue.ack(id, "COMMITTED", null) }
        queue.ack(id, status, code)
        assertNull(queue.next())
    }

    @Test fun inclusiveLimitAndOneMoreByteEvenWithoutReportedSize() {
        val limit = 16_777_216
        val advertised = item()
        source.size = limit + 1L
        queue.enqueue(advertised)
        assertEquals(limit + 1L, head()["byteLength"])
        assertEquals("same", head()["displayFileName"])
        expectFailure(advertised.deliveryId, "ERR_FILE_TOO_LARGE", "REJECTED")
        assertEquals(0, source.opened)
        source.size = null
        for (size in listOf(limit, limit + 1)) {
            val delivery = item()
            val id = delivery.deliveryId
            source.bytes = ByteArray(size)
            queue.enqueue(delivery)
            var received = 0
            while (received < limit) {
                val chunk = checkNotNull(queue.read(id, received))
                assertEquals(65_536, chunk.size)
                received += chunk.size
            }
            assertEquals("READING", head()["status"])
            if (size == limit) {
                assertNull(queue.read(id, received))
                assertEquals("EOF", head()["status"])
                queue.ack(id, "COMMITTED", null)
            } else {
                failWith("ERR_FILE_TOO_LARGE") { queue.read(id, received) }
                expectFailure(id, "ERR_FILE_TOO_LARGE", "REJECTED")
            }
        }
        assertEquals(2, source.closed)
    }

    @Test fun earlyParserRejectionAndStalledConsumerBothCloseTheDescriptor() {
        val first = item()
        queue.enqueue(first)
        val id = first.deliveryId
        queue.read(id, 0)
        failWith("ERR_NOT_COMPLETE") { queue.ack(id, "COMMITTED", null) }
        failWith("ERR_BAD_RECEIPT") { queue.ack(id, "REJECTED", "not a reason") }
        queue.ack(id, "REJECTED", "ERR_XML_UNSAFE_ENTITY")
        assertEquals(1, source.closed)
        val second = item()
        queue.enqueue(second)
        queue.read(second.deliveryId, 0)
        assertFalse(queue.expireReader(id))
        assertEquals("READING", head()["status"])
        assertTrue(queue.expireReader(second.deliveryId))
        assertEquals(2, source.closed)
        expectFailure(second.deliveryId, "ERR_INTAKE_TIMEOUT")
        assertEquals("ERR_XML_UNSAFE_ENTITY", queue.receipt(id)!!["reason"])
    }

    private class Source : GpxContent {
        var bytes = byteArrayOf(-17, -69, -65) + "<gpx>\r\n</gpx>".toByteArray()
        var step = Int.MAX_VALUE
        var size: Long? = null
        var persistent = false
        var revoked = false
        var revokeOnRead = false
        var readError = false
        var closeError = false
        var described = 0
        var opened = 0
        var closed = 0

        override fun checkRead(uri: Uri) {
            if (revoked) throw SecurityException("not a channel error message")
        }

        override fun describe(uri: Uri, flags: Int): GpxMetadata {
            described++
            checkRead(uri)
            return if (persistent) GpxMetadata("same", size, "source", "docs:42")
                else GpxMetadata("same", size)
        }

        override fun open(uri: Uri, length: Long?): InputStream {
            opened++
            return object : ByteArrayInputStream(bytes) {
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    if (readError) throw IOException("provider failed")
                    if (revokeOnRead) revoked = true
                    return super.read(b, off, minOf(len, step))
                }
                override fun close() {
                    closed++
                    super.close()
                    if (closeError) throw IOException("provider close failed")
                }
            }
        }
    }
}
