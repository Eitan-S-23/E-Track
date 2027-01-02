package com.wen.gaia.gaia

import android.app.Activity
import android.content.ClipData
import android.content.ContentProvider
import android.content.ContentValues
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [OtaEmbeddingBoundary::class])
class GpxImportBridgeTest {
    private val uri = Uri.parse("content://example/doc/42")
    private val forged = "f".repeat(32)
    private val received = mutableListOf<GpxDelivery>()

    private fun intake() = GpxIntake { item, done -> received.add(item); done() }

    private fun view() = Intent(Intent.ACTION_VIEW).apply {
        setDataAndType(uri, "application/octet-stream")
        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        putExtra("deliveryId", forged)
        putExtra("path", "/not/an/input.gpx")
    }

    private fun share() = Intent(Intent.ACTION_SEND).apply {
        type = "application/gpx+xml"
        putExtra(Intent.EXTRA_STREAM, uri)
        clipData = ClipData.newRawUri("route", uri)
        putExtra("deliveryId", forged)
    }

    @Suppress("DEPRECATION")
    @Test fun manifestDoesNotAdvertiseAllXmlOrBinaryFiles() {
        val app = RuntimeEnvironment.getApplication()
        fun offered(intent: Intent) = app.packageManager.queryIntentActivities(
            intent.setPackage(app.packageName), PackageManager.MATCH_DEFAULT_ONLY
        ).any { it.activityInfo.name == MainActivity::class.java.name }
        assertTrue(offered(share()))
        assertTrue(offered(view().setDataAndType(uri, "application/gpx+xml")))
        assertTrue(offered(view().setDataAndType(Uri.parse("content://example/route.gpx"), "text/xml")))
        assertFalse(offered(view().setDataAndType(Uri.parse("content://example/unrelated.xml"), "text/xml")))
        assertFalse(offered(view()))
        assertFalse(offered(share().setType("application/octet-stream")))
    }

    @Test fun coldAndWarmCallbacksRetainOneIdButIndependentSharesNeverCoalesce() {
        val receiver = intake()
        val cold = view()
        val warm = share()
        assertNull(checkNotNull(receiver.external(cold, cold = true)).data)
        receiver.external(cold, cold = false)
        val filtered = checkNotNull(receiver.external(warm, cold = false))
        assertNull(filtered.data)
        assertNull(filtered.clipData)
        assertFalse(filtered.hasExtra(Intent.EXTRA_STREAM))
        receiver.external(warm, cold = false)
        receiver.external(share(), cold = false)
        assertEquals(listOf("view", "share", "share"), received.map { it.intakeChannel })
        assertEquals(listOf("onCreate", "onNewIntent", "onNewIntent"), received.map { it.callback })
        assertEquals(3, received.map { it.deliveryId }.toSet().size)
        assertTrue(received.all { it.uri == uri && it.deliveryId != forged })
        assertEquals(Intent.FLAG_GRANT_READ_URI_PERMISSION, received.first().flags)
        assertEquals(uri, cold.data)
        assertTrue(warm.hasExtra(Intent.EXTRA_STREAM))
    }

    @Test fun restoredActivityReusesOnlyPrivatePendingIdsAndIgnoresTaskHistory() {
        val waiting = GpxIntake { item, _ -> received.add(item) }
        waiting.external(view(), cold = true)
        waiting.external(share(), cold = false)
        val saved = Bundle()
        waiting.save(saved)
        val restored = intake()
        restored.restore(saved)
        restored.external(view(), cold = true, restored = true)
        restored.external(share().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY), cold = true)
        assertEquals(listOf("view", "share", "view", "share"), received.map { it.intakeChannel })
        assertEquals(received.take(2), received.drop(2))
        val settled = Bundle()
        restored.save(settled)
        intake().restore(settled)
        assertEquals(4, received.size)
    }

    @Test fun extensionlessContentClipOnlyAndGenericMimeDoNotRequireAPath() {
        val receiver = intake()
        receiver.external(Intent(Intent.ACTION_VIEW, uri), cold = true)
        receiver.external(share().apply {
            removeExtra(Intent.EXTRA_STREAM)
            type = "text/xml; charset=UTF-8"
        }, cold = false)
        receiver.external(Intent(Intent.ACTION_SEND).apply {
            type = "*/*"
            putExtra(Intent.EXTRA_STREAM, uri)
        }, cold = false)
        assertEquals(listOf(null, "text/xml", "*/*"), received.map { it.mimeType })
        assertTrue(received.all { it.uri == uri })
    }

    @Test fun ignoresForeignActionsNonContentBadSharesAndUnrelatedMime() {
        val receiver = intake()
        assertNull(receiver.external(Intent(Intent.ACTION_VIEW, Uri.parse("trace://route")), true))
        assertNull(receiver.external(Intent(Intent.ACTION_SEND_MULTIPLE), false))
        receiver.external(Intent(Intent.ACTION_VIEW, Uri.parse("file:///unused.gpx")), true)
        receiver.external(Intent(Intent.ACTION_VIEW, Uri.parse("https://example.invalid/a.gpx")), false)
        receiver.external(view().setDataAndType(uri, "image/png"), false)
        receiver.external(share().putExtra(Intent.EXTRA_STREAM, "/not/a/content/uri"), false)
        receiver.external(share().putExtra(Intent.EXTRA_STREAM, Uri.parse("content://other/file")), false)
        receiver.external(share().apply { clipData!!.addItem(ClipData.Item(uri)) }, false)
        val text = Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_TEXT, "path.gpx")
        assertNull(receiver.external(text, false))
        assertEquals("path.gpx", text.getStringExtra(Intent.EXTRA_TEXT))
        assertTrue(received.isEmpty())
        val app = RuntimeEnvironment.getApplication()
        val content = AndroidGpxContent(app)
        assertThrows(SecurityException::class.java) {
            content.checkRead(Uri.parse("content://${app.packageName}.fileprovider/update"))
        }
        assertThrows(SecurityException::class.java) { content.checkRead(Uri.parse("file:///x.gpx")) }
    }

    @Test fun pickerResultSurvivesRecreationAndConsumesOnlyItsOwnRequestOnce() {
        val host = Robolectric.buildActivity(Activity::class.java).create().get()
        val first = intake()
        val id = first.pick(host)
        val request = checkNotNull(shadowOf(host).nextStartedActivityForResult)
        assertEquals(Intent.ACTION_OPEN_DOCUMENT, request.intent.action)
        assertTrue(request.intent.hasCategory(Intent.CATEGORY_OPENABLE))
        assertTrue(request.intent.getStringArrayExtra(Intent.EXTRA_MIME_TYPES)!!
            .contains("application/octet-stream"))
        assertNotEquals(CompanionBridge.ASSOCIATION_REQUEST, request.requestCode)
        assertEquals("ERR_PICKER_BUSY", assertThrows(GpxImportError::class.java) { first.pick(host) }.code)
        val out = Bundle()
        first.save(out)
        val restored = intake()
        restored.restore(out)
        restored.result(CompanionBridge.ASSOCIATION_REQUEST, Activity.RESULT_OK, view())
        assertTrue(received.isEmpty())
        restored.result(request.requestCode, Activity.RESULT_OK, view())
        restored.result(request.requestCode, Activity.RESULT_OK, view())
        assertEquals(id, received.single().deliveryId)
        assertEquals("picker", received.single().intakeChannel)
        assertEquals(uri, received.single().uri)
        val second = restored.pick(host)
        val another = checkNotNull(shadowOf(host).nextStartedActivityForResult)
        restored.result(request.requestCode, Activity.RESULT_OK, view())
        restored.result(another.requestCode, Activity.RESULT_CANCELED, null)
        assertEquals(2, received.size)
        assertEquals(second, received.last().deliveryId)
        assertEquals("ERR_PICK_CANCELLED", received.last().failure)
        assertNull(received.last().uri)
    }

    @Test fun embeddingNeverAutoRoutesFilesButStillReceivesTraceLinks() {
        OtaEmbeddingBoundary.initialUris.clear()
        OtaEmbeddingBoundary.newUris.clear()
        val activity = Robolectric.buildActivity(MainActivity::class.java,
            view().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)).create().get()
        val warm = MainActivity::class.java.getDeclaredMethod("onNewIntent", Intent::class.java)
        warm.isAccessible = true
        warm.invoke(activity, view().addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY))
        val trace = "trace://share/existing-link"
        warm.invoke(activity, Intent(Intent.ACTION_VIEW, Uri.parse(trace)))
        assertEquals(listOf<String?>(null), OtaEmbeddingBoundary.initialUris)
        assertEquals(listOf(null, trace), OtaEmbeddingBoundary.newUris)
        assertEquals(trace, activity.intent.dataString)
        assertFalse(activity.shouldDestroyEngineWithHost())
    }

    @Test fun providerLabelIsNotAPathAndDocumentShapeAloneIsNotPersistence() {
        val app = RuntimeEnvironment.getApplication()
        val provider = Robolectric.setupContentProvider(Provider::class.java, "example")
        var grant = PackageManager.PERMISSION_GRANTED
        val client = object : ContextWrapper(app) {
            override fun checkUriPermission(uri: Uri, pid: Int, uid: Int, modeFlags: Int): Int {
                assertEquals(Intent.FLAG_GRANT_READ_URI_PERMISSION, modeFlags)
                return grant
            }
        }
        val content = AndroidGpxContent(client)
        val doc = Uri.parse("content://example/document/42")
        val meta = content.describe(doc, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        assertEquals("route", meta.displayFileName)
        assertNull(meta.documentId)
        assertNull(meta.authority)
        assertEquals(provider.bytes.size.toLong(), meta.byteLength)
        content.open(doc, meta.byteLength).use { assertArrayEquals(provider.bytes, it.readBytes()) }
        grant = PackageManager.PERMISSION_DENIED
        assertThrows(SecurityException::class.java) { content.describe(doc, 0) }
    }

    class Provider : ContentProvider() {
        val bytes = "<gpx>\r\n</gpx>".toByteArray()
        override fun onCreate() = true
        override fun getType(uri: Uri) = "application/octet-stream"
        override fun query(uri: Uri, projection: Array<out String>?, selection: String?,
                           selectionArgs: Array<out String>?, sortOrder: String?) =
            MatrixCursor(arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)).apply {
                addRow(arrayOf<Any>("../provider\\route", bytes.size))
            }
        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            assertEquals("r", mode)
            val pipe = ParcelFileDescriptor.createPipe()
            ParcelFileDescriptor.AutoCloseOutputStream(pipe[1]).use { it.write(bytes) }
            return pipe[0]
        }
        override fun insert(uri: Uri, values: ContentValues?): Uri = error("read only")
        override fun update(uri: Uri, values: ContentValues?, selection: String?,
                            selectionArgs: Array<out String>?): Int = error("read only")
        override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
            error("read only")
    }

    @Test fun actualMethodChannelSerializesReadsAndRequiresAnExplicitTerminalAck() {
        val app = RuntimeEnvironment.getApplication()
        val bytes = "<gpx>\r\n</gpx>".toByteArray()
        val threads = mutableSetOf<Thread>()
        val content = object : GpxContent {
            override fun describe(uri: Uri, flags: Int): GpxMetadata {
                threads.add(Thread.currentThread())
                return GpxMetadata("name", bytes.size.toLong())
            }
            override fun checkRead(uri: Uri) {
                threads.add(Thread.currentThread())
            }
            override fun open(uri: Uri, length: Long?): InputStream {
                threads.add(Thread.currentThread())
                return ByteArrayInputStream(bytes)
            }
        }
        val interrupted = GpxDelivery(GpxDelivery.newId(), "view", "onCreate", uri,
            Intent.FLAG_GRANT_READ_URI_PERMISSION, "application/gpx+xml")
        val oldEpoch = GpxDelivery.newId()
        val newEpoch = GpxDelivery.newId()
        val old = GpxImportQueue(app, content, oldEpoch)
        old.enqueue(interrupted)
        assertEquals(false, old.next()!!["canReview"])
        old.close()
        threads.clear()
        val queue = GpxImportQueue(app, content, newEpoch)
        val bridge = GpxImportBridge { queue }
        val receiver = GpxIntake(bridge::enqueue)
        val messenger = CompanionMessenger()
        val name = "trace/gpx_import"
        fun invoke(method: String, args: Map<String, Any?>? = null): CompanionReply {
            val reply = messenger.incoming(name, method, args)
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (reply.replies == 0 && System.nanoTime() < deadline) {
                shadowOf(Looper.getMainLooper()).idle()
                if (reply.replies == 0) Thread.sleep(5)
            }
            assertEquals(1, reply.replies)
            return reply
        }

        bridge.install(messenger)
        bridge.install(messenger)
        receiver.external(view(), cold = true)
        assertEquals("ERR_NOT_FOREGROUND", invoke("pick").errorCode)
        val prior = invoke("next").requireSuccess() as Map<*, *>
        assertEquals(interrupted.deliveryId, prior["deliveryId"])
        assertEquals(true, prior["canReview"])
        assertEquals(newEpoch, prior["processEpoch"])
        val stop = mapOf("deliveryId" to interrupted.deliveryId,
            "status" to "ABORTED", "reason" to "ERR_INTAKE_UNBOUND")
        assertEquals("ERR_NOT_INTERRUPTED",
            invoke("ack", stop + ("processEpoch" to oldEpoch)).errorCode)
        val stopped = invoke("ack", stop + ("processEpoch" to newEpoch)).requireSuccess() as Map<*, *>
        assertEquals("ABORTED", stopped["status"])
        assertEquals("ERR_INTAKE_UNBOUND", stopped["reason"])
        assertEquals(stopped, invoke("receipt", mapOf("deliveryId" to interrupted.deliveryId)).requireSuccess())
        val head = invoke("next").requireSuccess() as Map<*, *>
        val key = mapOf("deliveryId" to head["deliveryId"])
        assertEquals("READY", head["status"])
        assertEquals(false, head["canReview"])
        assertEquals("ERR_NOT_INTERRUPTED", invoke("ack", stop + key +
            ("processEpoch" to newEpoch)).errorCode)
        assertFalse(head.containsKey("uri"))
        assertNotEquals(forged, head["deliveryId"])
        assertEquals(head, invoke("next").requireSuccess())
        assertEquals("ERR_ARGUMENT", invoke("read", key).errorCode)
        val ack = key + ("status" to "COMMITTED")
        assertEquals("ERR_NOT_COMPLETE", invoke("ack", ack).errorCode)
        val read = key + ("offset" to 0)
        assertArrayEquals(bytes, invoke("read", read).requireSuccess() as ByteArray)
        assertEquals("ERR_OFFSET", invoke("read", read).errorCode)
        assertNull(invoke("read", key + ("offset" to bytes.size)).requireSuccess())
        val eof = invoke("next").requireSuccess() as Map<*, *>
        assertEquals("EOF", eof["status"])
        assertEquals(false, eof["acknowledged"])
        val receipt = invoke("ack", ack).requireSuccess() as Map<*, *>
        assertEquals(true, receipt["acknowledged"])
        assertEquals(receipt, invoke("receipt", key).requireSuccess())
        assertEquals(receipt, invoke("ack", ack).requireSuccess())
        assertNull(invoke("next").requireSuccess())
        assertEquals("onAvailable", messenger.sent.single().call.method)
        assertNotSame(Looper.getMainLooper().thread, threads.single())
        queue.close()
    }
}
