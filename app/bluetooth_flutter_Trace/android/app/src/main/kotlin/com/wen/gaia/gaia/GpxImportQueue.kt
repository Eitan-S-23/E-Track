package com.wen.gaia.gaia

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri
import android.os.Process
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import java.io.File
import java.io.FilterInputStream
import java.io.InputStream
import java.util.UUID

internal class GpxImportError(val code: String) : Exception(code)

internal data class GpxDelivery(
    val deliveryId: String,
    val intakeChannel: String,
    val callback: String,
    val uri: Uri?,
    val flags: Int,
    val mimeType: String?,
    val failure: String? = null,
) {
    companion object {
        fun newId(): String = UUID.randomUUID().toString().replace("-", "")
    }
}

internal data class GpxMetadata(
    val displayFileName: String,
    val byteLength: Long?,
    val authority: String? = null,
    val documentId: String? = null,
)

internal interface GpxContent {
    fun describe(uri: Uri, flags: Int): GpxMetadata
    fun checkRead(uri: Uri)
    fun open(uri: Uri, length: Long?): InputStream
}

internal class AndroidGpxContent(private val app: Context) : GpxContent {
    private val resolver = app.contentResolver
    private val read = Intent.FLAG_GRANT_READ_URI_PERMISSION

    override fun checkRead(uri: Uri) {
        // Never use the app's ambient file access on behalf of an exported activity.
        if (uri.scheme != "content" || uri.authority.isNullOrBlank() ||
            uri.authority?.substringAfterLast('@').equals("${app.packageName}.fileprovider", true) ||
            app.checkUriPermission(uri, Process.myPid(), Process.myUid(), read) !=
            PackageManager.PERMISSION_GRANTED) {
            throw SecurityException()
        }
    }

    override fun describe(uri: Uri, flags: Int): GpxMetadata {
        checkRead(uri)
        val document = runCatching {
            if (!DocumentsContract.isDocumentUri(app, uri)) return@runCatching null
            DocumentsContract.getDocumentId(uri)?.takeIf {
                it.isNotBlank() && it.length <= 4096 && '\u0000' !in it
            }
        }.getOrNull()
        if (document != null && flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION != 0) {
            // A provider can decline persistence and still allow a temporary read.
            try {
                resolver.takePersistableUriPermission(uri, read)
            } catch (_: SecurityException) {
                checkRead(uri)
            }
        }
        val stable = document != null && resolver.persistedUriPermissions.any {
            it.uri == uri && it.isReadPermission
        }
        var name: String? = null
        var size: Long? = null
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        // Some one-shot providers implement openFile but no OpenableColumns.
        // A refused grant must still fail, unlike unsupported metadata.
        val metadata = try {
            resolver.query(uri, columns, null, null, null)
        } catch (_: UnsupportedOperationException) {
            null
        } catch (_: IllegalArgumentException) {
            null
        }
        metadata?.use { cursor ->
            if (cursor.moveToFirst()) {
                val n = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val s = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (n >= 0) name = cursor.getString(n)
                if (s >= 0 && !cursor.isNull(s)) size = cursor.getLong(s).takeIf { it >= 0 }
            }
        }
        checkRead(uri)
        val label = name?.substringAfterLast('/')?.substringAfterLast('\\')
            ?.filterNot { it.isISOControl() }?.trim()?.take(255)
            ?.takeUnless { it.isBlank() || it == "." || it == ".." } ?: "document"
        return if (stable) GpxMetadata(label, size, uri.authority, document)
               else GpxMetadata(label, size)
    }

    override fun open(uri: Uri, length: Long?): InputStream {
        val asset = resolver.openAssetFileDescriptor(uri, "r")
            ?: throw GpxImportError("ERR_INTAKE_INCOMPLETE")
        try {
            val declared = asset.length
            if (declared > GpxImportQueue.MAX_BYTES) throw GpxImportError("ERR_FILE_TOO_LARGE")
            if (declared >= 0 && length != null && declared != length) {
                throw GpxImportError("ERR_LENGTH_MISMATCH")
            }
            // createInputStream owns the descriptor, including non-zero asset offsets.
            return object : FilterInputStream(asset.createInputStream()) {
                private var received = 0L

                override fun read(bytes: ByteArray, offset: Int, count: Int): Int {
                    val n = super.read(bytes, offset, count)
                    if (n > 0) received += n
                    if (n == -1) {
                        asset.parcelFileDescriptor.checkError()
                        if (declared >= 0 && received != declared) {
                            throw GpxImportError("ERR_LENGTH_MISMATCH")
                        }
                    }
                    return n
                }
            }
        } catch (e: Exception) {
            asset.close()
            throw e
        }
    }
}

/**
 * Single owner on the bridge's serial worker. Only the private inbox knows the
 * URI; Dart owns the single staging file, parsing, durable binding and publish.
 * EOF is NOT a commit. A restored EOF must reconcile the existing store op.
 */
internal class GpxImportQueue(
    context: Context,
    private val content: GpxContent,
    private val processEpoch: String = PROCESS_EPOCH,
) : SQLiteOpenHelper(context, File(context.noBackupFilesDir, "gpx-inbox.db").path, null, 2) {

    companion object {
        // Shared across Activity/engine recreation. Never supplied by an Intent.
        private val PROCESS_EPOCH = GpxDelivery.newId()
        const val MAX_BYTES = 16 * 1024 * 1024
        const val CHUNK_BYTES = 64 * 1024
        private const val TABLE = "deliveries"
        private val idFormat = Regex("[0-9a-f]{32}")
        private val reasonFormat = Regex("ERR_[A-Z0-9_]{1,80}")
        private val terminal = setOf("ABORTED", "REJECTED", "COMMITTED")
    }

    override fun onConfigure(db: SQLiteDatabase) {
        db.execSQL("PRAGMA synchronous=FULL")
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("""
            CREATE TABLE deliveries (
                seq INTEGER PRIMARY KEY,
                deliveryId TEXT NOT NULL UNIQUE,
                intakeChannel TEXT NOT NULL,
                callback TEXT NOT NULL,
                receivedAtUtcMs INTEGER NOT NULL,
                mimeType TEXT,
                uri TEXT,
                flags INTEGER NOT NULL,
                displayFileName TEXT,
                byteLength INTEGER,
                authority TEXT,
                documentId TEXT,
                status TEXT NOT NULL CHECK(status IN
                    ('QUEUED','READY','READING','EOF','ABORTED','REJECTED','COMMITTED')),
                reason TEXT,
                acknowledged INTEGER NOT NULL DEFAULT 0 CHECK(acknowledged IN (0,1)),
                offeredBy TEXT,
                CHECK(acknowledged=0 OR status IN ('ABORTED','REJECTED','COMMITTED')),
                CHECK((authority IS NULL) = (documentId IS NULL))
            )
        """.trimIndent())
        db.execSQL("CREATE INDEX delivery_fifo ON deliveries(acknowledged,seq)")
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        check(oldVersion == 1 && newVersion == 2) { "Unsupported GPX inbox schema" }
        // Never infer a previous process for a legacy row.
        db.execSQL("ALTER TABLE deliveries ADD COLUMN offeredBy TEXT")
    }

    private data class Entry(
        val id: String,
        val uri: Uri?,
        val flags: Int,
        val length: Long?,
        val status: String,
        val reason: String?,
        val acknowledged: Boolean,
        val offeredBy: String?,
        val canReview: Boolean,
        val message: Map<String, Any?>,
    )

    private fun find(id: String? = null): Entry? {
        val selection = if (id == null) "acknowledged=0" else "deliveryId=?"
        return writableDatabase.query(
            TABLE, null, selection, id?.let { arrayOf(it) }, null, null, "seq", "1"
        ).use { cursor ->
            if (!cursor.moveToFirst()) return@use null
            fun text(name: String): String? = cursor.getString(cursor.getColumnIndexOrThrow(name))
            val key = checkNotNull(text("deliveryId"))
            val state = checkNotNull(text("status"))
            val length = text("byteLength")?.toLong()
            val acknowledged = text("acknowledged") == "1"
            val offeredBy = text("offeredBy")
            val canReview = !acknowledged && active == null &&
                (state == "READY" || state == "EOF") && offeredBy != null &&
                idFormat.matches(offeredBy) && offeredBy != processEpoch
            Entry(
                key, text("uri")?.let { Uri.parse(it) }, checkNotNull(text("flags")).toInt(),
                length, state, text("reason"), acknowledged, offeredBy, canReview,
                mapOf(
                    "deliveryId" to key,
                    "processEpoch" to processEpoch,
                    "canReview" to canReview,
                    "intakeChannel" to text("intakeChannel"),
                    "callback" to text("callback"),
                    "receivedAtUtcMs" to checkNotNull(text("receivedAtUtcMs")).toLong(),
                    "mimeType" to text("mimeType"),
                    "displayFileName" to text("displayFileName"),
                    "byteLength" to length,
                    "authority" to text("authority"),
                    "documentId" to text("documentId"),
                    "status" to state,
                    "reason" to text("reason"),
                    "acknowledged" to acknowledged,
                )
            )
        }
    }

    private fun update(row: Entry, status: String, reason: String? = null,
                       extra: ContentValues.() -> Unit = {}) {
        val values = ContentValues().apply {
            put("status", status)
            put("reason", reason)
            if (status in terminal || status == "EOF") putNull("uri")
            extra()
        }
        check(writableDatabase.update(TABLE, values,
            "deliveryId=? AND status=? AND acknowledged=0", arrayOf(row.id, row.status)) == 1)
    }

    fun enqueue(delivery: GpxDelivery) {
        require(idFormat.matches(delivery.deliveryId))
        if (find(delivery.deliveryId) != null) return
        val values = ContentValues().apply {
            put("deliveryId", delivery.deliveryId)
            put("intakeChannel", delivery.intakeChannel)
            put("callback", delivery.callback)
            put("receivedAtUtcMs", System.currentTimeMillis())
            put("mimeType", delivery.mimeType)
            put("flags", delivery.flags)
            put("uri", delivery.uri?.toString())
            put("status", if (delivery.failure == null) "QUEUED" else "ABORTED")
            put("reason", delivery.failure)
        }
        writableDatabase.insertOrThrow(TABLE, null, values)
        // Commit the original id before even querying a provider. Take a
        // persistable grant, if offered, without waiting for the Flutter engine.
        if (delivery.failure == null) prepare(checkNotNull(find(delivery.deliveryId)))
    }

    private fun prepare(row: Entry) {
        val meta = try {
            content.describe(checkNotNull(row.uri), row.flags)
        } catch (e: Exception) {
            fail(row, e)
            return
        }
        val oversized = meta.byteLength != null && meta.byteLength > MAX_BYTES
        update(row, if (oversized) "REJECTED" else "READY",
            if (oversized) "ERR_FILE_TOO_LARGE" else null) {
            put("displayFileName", meta.displayFileName)
            put("byteLength", meta.byteLength)
            put("authority", meta.authority)
            put("documentId", meta.documentId)
        }
    }

    fun receipt(id: String): Map<String, Any?>? = find(id)?.message

    fun next(): Map<String, Any?>? {
        var head = find() ?: return null
        if (head.status == "QUEUED") {
            prepare(head)
            head = checkNotNull(find(head.id))
        }
        if (head.status == "READY" && head.offeredBy == null) {
            // Stamp only the first offer, before Dart can claim its stage.
            // A later cold wake or a lost reply must not refresh this stamp.
            writableDatabase.update(TABLE, ContentValues().apply {
                put("offeredBy", processEpoch)
            }, "deliveryId=? AND status='READY' AND acknowledged=0 AND offeredBy IS NULL",
                arrayOf(head.id))
        } else if (head.status == "READING" && active?.id != head.id) {
            update(head, "ABORTED", "ERR_INTAKE_INTERRUPTED")
        } else {
            return head.message
        }
        return receipt(head.id)
    }

    private fun fail(row: Entry, error: Exception): String {
        val code = when (error) {
            is SecurityException -> "ERR_PERMISSION_LOST"
            is GpxImportError -> error.code
            else -> "ERR_INTAKE_INCOMPLETE"
        }
        update(row, if (code == "ERR_FILE_TOO_LARGE") "REJECTED" else "ABORTED", code)
        return code
    }

    private data class Reader(val id: String, val stream: InputStream, var offset: Int = 0)
    private var active: Reader? = null

    private fun closeReader() {
        val reader = active
        active = null
        reader?.stream?.close()
    }

    /** No seek or implicit restart. A duplicated channel call cannot skip a chunk. */
    fun read(id: String, offset: Int): ByteArray? {
        var row = find()?.takeIf { it.id == id } ?: throw GpxImportError("ERR_NOT_HEAD")
        if (row.status != "READY" && row.status != "READING") {
            throw GpxImportError(row.reason ?: "ERR_NOT_READABLE")
        }
        if (offset != (active?.offset ?: 0)) throw GpxImportError("ERR_OFFSET")
        if (row.status == "READY") {
            check(active == null)
            update(row, "READING")
            row = row.copy(status = "READING")
        } else if (active?.id != id) {
            throw GpxImportError(fail(row, GpxImportError("ERR_INTAKE_INTERRUPTED")))
        }
        try {
            val uri = checkNotNull(row.uri)
            content.checkRead(uri)
            val reader = active ?: Reader(id, content.open(uri, row.length)).also { active = it }
            // Probe one byte beyond the inclusive limit. Neither a reported
            // size nor a short read means EOF.
            val buffer = ByteArray(minOf(CHUNK_BYTES, MAX_BYTES - offset + 1))
            val count = reader.stream.read(buffer, 0, buffer.size)
            content.checkRead(uri)
            if (count > MAX_BYTES - offset) throw GpxImportError("ERR_FILE_TOO_LARGE")
            if (count == -1) {
                if (row.length != null && offset.toLong() != row.length) {
                    throw GpxImportError("ERR_LENGTH_MISMATCH")
                }
                closeReader()
            } else {
                if (count !in 1..buffer.size) throw GpxImportError("ERR_INTAKE_INCOMPLETE")
                reader.offset += count
                if (reader.offset.toLong() > (row.length ?: MAX_BYTES.toLong())) {
                    throw GpxImportError("ERR_LENGTH_MISMATCH")
                }
                return if (count == buffer.size) buffer else buffer.copyOf(count)
            }
        } catch (e: Exception) {
            runCatching { closeReader() }
            throw GpxImportError(fail(row, e))
        }
        update(row, "EOF") { put("byteLength", offset.toLong()) }
        return null
    }

    fun expireReader(id: String): Boolean {
        if (active?.id != id) return false
        runCatching { closeReader() }
        update(checkNotNull(find(id)), "ABORTED", "ERR_INTAKE_TIMEOUT")
        return true
    }

    /** Terminal result from GpxOriginalStore, or acknowledgment of a native
     * failure. Keep a durable receipt so a dropped response is harmless. */
    fun ack(id: String, status: String, reason: String?, epoch: String? = null): Map<String, Any?> {
        val row = find(id) ?: throw GpxImportError("ERR_UNKNOWN_DELIVERY")
        if (status !in terminal || (status == "COMMITTED" && reason != null) ||
            (status != "COMMITTED" && (reason == null || !reasonFormat.matches(reason)))) {
            throw GpxImportError("ERR_BAD_RECEIPT")
        }
        if (row.status in terminal && (row.status != status || row.reason != reason)) {
            throw GpxImportError("ERR_RECEIPT_CONFLICT")
        }
        if (row.acknowledged) return row.message
        if (find()?.id != id) throw GpxImportError("ERR_NOT_HEAD")
        if (reason == "ERR_INTAKE_UNBOUND" &&
            (status != "ABORTED" || epoch != processEpoch || !row.canReview)) {
            throw GpxImportError("ERR_NOT_INTERRUPTED")
        }
        if (status == "COMMITTED" && row.status != "EOF") {
            throw GpxImportError("ERR_NOT_COMPLETE")
        }
        // A parser rejection can end consumption early. A secondary close
        // error cannot turn that durable negative result into a success.
        if (active?.id == id) runCatching { closeReader() }
        update(row, status, reason) { put("acknowledged", 1L) }
        return checkNotNull(receipt(id))
    }

    override fun close() {
        try {
            closeReader()
        } finally {
            super.close()
        }
    }
}
