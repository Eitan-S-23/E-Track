package com.wen.gaia.gaia

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.WeakHashMap
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** Activity-owned proof of a callback. Intent extras are never delivery ids. */
internal class GpxIntake(private val submit: (GpxDelivery, () -> Unit) -> Unit) {
    private val seen = WeakHashMap<Intent, Boolean>()
    private val inTransit = mutableMapOf<String, GpxDelivery>()
    private var pickerId: String? = null
    private var requestCode = FIRST_REQUEST - 1

    companion object {
        private const val FIRST_REQUEST = 0x6000
        private const val STATE = "trace.gpx.intake.v1"
        private val types = setOf(
            "application/gpx+xml", "application/gpx", "application/x-gpx", "application/x-gpx+xml",
            "application/octet-stream", "application/xml", "text/xml", "text/plain",
        )
    }

    private fun send(delivery: GpxDelivery) {
        inTransit[delivery.deliveryId] = delivery
        submit(delivery) { inTransit.remove(delivery.deliveryId) }
    }

    fun save(out: Bundle) {
        out.putBundle(STATE, Bundle().apply {
            putString("picker", pickerId)
            putInt("request", requestCode)
            // Cover recreation between the main-thread callback and the
            // worker's first commit. Already inserted ids are no-ops.
            // Bundle keys are unordered; keep the FIFO order in the value.
            putParcelableArrayList("pending", inTransit.values.mapTo(ArrayList<Bundle>()) { item ->
                Bundle().apply {
                    putString("id", item.deliveryId)
                    putString("channel", item.intakeChannel)
                    putString("callback", item.callback)
                    putString("uri", item.uri?.toString())
                    putInt("flags", item.flags)
                    putString("type", item.mimeType)
                    putString("failure", item.failure)
                }
            })
        })
    }

    @Suppress("DEPRECATION")
    fun restore(saved: Bundle?) {
        val state = saved?.getBundle(STATE) ?: return
        pickerId = state.getString("picker")
        requestCode = state.getInt("request", FIRST_REQUEST - 1)
        for (item in state.getParcelableArrayList<Bundle>("pending").orEmpty()) {
            send(GpxDelivery(
                checkNotNull(item.getString("id")), checkNotNull(item.getString("channel")),
                checkNotNull(item.getString("callback")),
                item.getString("uri")?.let { Uri.parse(it) }, item.getInt("flags"),
                item.getString("type"), item.getString("failure")
            ))
        }
    }

    /** Return a copy with file data removed BEFORE Flutter's automatic linking.
     * Non-file links and private OTA routing remain with MainActivity. */
    fun external(intent: Intent, cold: Boolean, restored: Boolean = false): Intent? {
        val channel = when (intent.action) {
            Intent.ACTION_VIEW -> if (intent.scheme == "content" || intent.scheme == "file") "view"
                else return null
            Intent.ACTION_SEND -> "share"
            else -> return null
        }
        val type = mime(intent)
        val uri = if (supported(type)) singleContent(intent, channel == "share") else null
        if (uri == null) {
            // Leave text shares and unrelated plugin callbacks alone. A file
            // URI must never become a Flutter navigation route.
            return if (intent.scheme == "content" || intent.scheme == "file") {
                Intent(intent).setDataAndType(null, intent.type)
            } else null
        }
        val filtered = Intent(intent).apply {
            setDataAndType(null, intent.type)
            clipData = null
            replaceExtras(null as Bundle?)
        }
        if (seen.put(intent, true) != null || restored ||
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return filtered

        send(GpxDelivery(GpxDelivery.newId(), channel, if (cold) "onCreate" else "onNewIntent",
            uri, grants(intent), type))
        return filtered
    }

    @Suppress("DEPRECATION")
    fun pick(host: Activity): String {
        if (pickerId != null) throw GpxImportError("ERR_PICKER_BUSY")
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, types.toTypedArray())
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        val id = GpxDelivery.newId()
        pickerId = id
        requestCode = if (requestCode == 0x6fff) FIRST_REQUEST else requestCode + 1
        try {
            host.startActivityForResult(intent, requestCode)
        } catch (_: Exception) {
            pickerId = null
            throw GpxImportError("ERR_PICKER_UNAVAILABLE")
        }
        return id
    }

    fun result(request: Int, result: Int, data: Intent?) {
        val id = pickerId ?: return
        if (request != requestCode) return
        pickerId = null
        val type = data?.let { mime(it) }
        val uri = if (result == Activity.RESULT_OK && data != null && supported(type)) {
            singleContent(data, false)
        } else null
        val failure = when {
            result == Activity.RESULT_CANCELED -> "ERR_PICK_CANCELLED"
            uri == null -> "ERR_INVALID_DOCUMENT"
            else -> null
        }
        send(GpxDelivery(id, "picker", "onActivityResult", uri,
            data?.let { grants(it) } ?: 0, type, failure))
    }

    private fun supported(type: String?) =
        type == null || type in types || type == "*/*" || type == "application/*"

    private fun mime(intent: Intent) = intent.type?.substringBefore(';')?.trim()?.lowercase()
        ?.take(128)?.ifBlank { null }

    private fun grants(intent: Intent) = intent.flags and
        (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)

    @Suppress("DEPRECATION")
    private fun singleContent(intent: Intent, share: Boolean): Uri? {
        try {
            val clip = intent.clipData
            if (clip != null && clip.itemCount != 1) return null
            val extra = if (share && intent.hasExtra(Intent.EXTRA_STREAM)) {
                intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM) ?: return null
            } else null
            // Android may mirror EXTRA_STREAM into ClipData. Conflicting
            // alternatives or multiple files are not a single delivery.
            val uri = listOfNotNull(intent.data, extra, clip?.getItemAt(0)?.uri)
                .distinct().singleOrNull() ?: return null
            return uri.takeIf {
                it.scheme == "content" && !it.authority.isNullOrBlank() &&
                    it.toString().length <= 8192 && '\u0000' !in it.authority.orEmpty()
            }
        } catch (_: RuntimeException) {
            // Malformed parcelable from an external sender.
            return null
        }
    }
}

/**
 * trace/gpx_import (StandardMethodCodec). One consumer drains next() on startup
 * and onAvailable (a wakeup, not a delivery). pick() returns the new request id.
 * next() -> null or {deliveryId, intakeChannel, callback, receivedAtUtcMs,
 * mimeType?, displayFileName?, byteLength?, authority?, documentId?, status,
 * reason?, acknowledged, processEpoch, canReview}. Only the non-null
 * authority/documentId pair proves a persistent document.
 * canReview means an idle READY/EOF offered by an earlier native process.
 * It is NOT proof that the Dart writer stopped or that no binding exists.
 *
 * Bind deliveryId to the store op BEFORE read({deliveryId, offset}) -> bytes
 * or null at EOF. Reconcile an existing binding before attempting a new read.
 * ack({deliveryId, status: COMMITTED|REJECTED|ABORTED, reason?: ERR_*}) only
 * after a durable result; echo native failures unchanged. receipt({deliveryId})
 * reads back a lost reply. For ABORTED/ERR_INTAKE_UNBOUND include the current
 * processEpoch and retain the store's review evidence. No new success status.
 * onQueueError reports an unconfirmed inbox write.
 */
internal class GpxImportBridge(private val newQueue: () -> GpxImportQueue) {
    companion object {
        const val CHANNEL = "trace/gpx_import"
        private var instance: GpxImportBridge? = null

        // Main-thread entry. The cached Flutter engine can outlive its Activity.
        fun shared(context: Context): GpxImportBridge {
            val app = context.applicationContext
            return instance ?: GpxImportBridge {
                GpxImportQueue(app, AndroidGpxContent(app))
            }.also { instance = it }
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = ScheduledThreadPoolExecutor(1) { work ->
        Thread(work, "gpx-import").apply { isDaemon = true }
    }.apply {
        removeOnCancelPolicy = true
        setKeepAliveTime(90, TimeUnit.SECONDS)
        allowCoreThreadTimeOut(true)
    }
    private val queue by lazy { newQueue() }
    private var expiry: ScheduledFuture<*>? = null
    private var foreground = WeakReference<MainActivity>(null)
    private var messenger: BinaryMessenger? = null
    private var channel: MethodChannel? = null

    fun install(target: BinaryMessenger) {
        if (messenger === target) return
        channel?.setMethodCallHandler(null)
        messenger = target
        channel = MethodChannel(target, CHANNEL).also { it.setMethodCallHandler(::handle) }
    }

    fun lifecycle(host: MainActivity, resumed: Boolean) {
        if (resumed) {
            foreground = WeakReference(host)
            channel?.invokeMethod("onAvailable", null)
        } else if (foreground.get() === host) {
            foreground.clear()
        }
    }

    fun enqueue(item: GpxDelivery, stored: () -> Unit) {
        worker.execute {
            try {
                queue.enqueue(item)
                main.post {
                    stored()
                    channel?.invokeMethod("onAvailable", null)
                }
            } catch (_: Exception) {
                reportError(item.deliveryId)
            }
        }
    }

    private fun reportError(id: String) {
        main.post {
            channel?.invokeMethod("onQueueError", mapOf("deliveryId" to id, "code" to "ERR_INBOX"))
        }
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "pick") {
            val host = foreground.get()
            if (host == null || host.isFinishing || host.isDestroyed) {
                result.error("ERR_NOT_FOREGROUND", "Picker requires a resumed activity", null)
                return
            }
            try {
                result.success(host.gpxIntake.pick(host))
            } catch (e: GpxImportError) {
                result.error(e.code, e.code, null)
            }
            return
        }
        if (call.method !in setOf("next", "read", "ack", "receipt")) {
            result.notImplemented()
            return
        }
        worker.execute {
            try {
                val args = call.arguments as? Map<*, *>
                fun text(key: String): String = args?.get(key) as? String
                    ?: throw GpxImportError("ERR_ARGUMENT")
                val value = when (call.method) {
                    "next" -> queue.next()
                    "receipt" -> queue.receipt(text("deliveryId"))
                    "read" -> read(text("deliveryId"), args?.get("offset") as? Int
                        ?: throw GpxImportError("ERR_ARGUMENT"))
                    else -> {
                        val reason = args?.get("reason")
                        if (reason != null && reason !is String) throw GpxImportError("ERR_ARGUMENT")
                        queue.ack(text("deliveryId"), text("status"), reason as String?,
                            args?.get("processEpoch") as? String)
                    }
                }
                main.post { result.success(value) }
            } catch (e: Exception) {
                val code = (e as? GpxImportError)?.code ?: "ERR_INBOX"
                main.post { result.error(code, code, null) }
            }
        }
    }

    private fun read(id: String, offset: Int): ByteArray? {
        val bytes = queue.read(id, offset)
        expiry?.cancel(false)
        if (bytes != null) {
            // A vanished Dart consumer must not own a grant/descriptor forever.
            expiry = worker.schedule({
                try {
                    if (queue.expireReader(id)) {
                        main.post { channel?.invokeMethod("onAvailable", null) }
                    }
                } catch (_: Exception) {
                    reportError(id)
                }
            }, 60, TimeUnit.SECONDS)
        }
        return bytes
    }
}
