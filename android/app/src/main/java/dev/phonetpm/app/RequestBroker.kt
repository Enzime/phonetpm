package dev.phonetpm.app

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.VibratorManager
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import uniffi.phonetpm_mobile.Request
import uniffi.phonetpm_mobile.RequestEvent
import uniffi.phonetpm_mobile.Response
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** A request from a host that needs the user's decision on screen. */
class PendingRequest(
    /** The library's id for the request. */
    val id: Long,
    val peerId: String,
    /** Sanitized paired host name, or the sanitized name the peer claims while pairing. */
    val hostName: String,
    val request: Request,
    /** Sanitized label of the requested key; `null` for pairing. */
    val keyLabel: String?,
) {
    internal val future = CompletableFuture<Response>()

    /**
     * How often the host asked again after losing the connection. That may be
     * for another command (decrypting a file twice makes the same request
     * twice), so an approval only counts if this has not changed meanwhile.
     */
    @Volatile
    var resumed = 0
        private set

    @Volatile
    private var deadline = System.nanoTime() + TIMEOUT_NANOS

    /** The host has just asked again, so its time starts anew. */
    internal fun resume() {
        resumed++
        deadline = System.nanoTime() + TIMEOUT_NANOS
    }

    /** Blocks until decided; throws [TimeoutException] once the time is up. */
    internal fun await(): Response {
        while (true) {
            try {
                return future.get(deadline - System.nanoTime(), TimeUnit.NANOSECONDS)
            } catch (e: TimeoutException) {
                if (deadline - System.nanoTime() <= 0) throw e
            }
        }
    }

    /** True once answered (by the user, a timeout, or a host removal). */
    val decided: Boolean
        get() = future.isDone

    /** The host as shown to the user: name plus short peer id. */
    val host: String = hostLabel(hostName, peerId)

    val action: String = when (request) {
        is Request.Pair -> "Pairing"
        is Request.Sign -> "SSH signature"
        is Request.Ecdh, is Request.Unwrap -> "age decrypt"
        Request.ListKeys, Request.PushEndpoint -> throw IllegalArgumentException("no user decision for $request")
    }

    /** Sanitized free text the requester attached, if any. */
    val description: String? = when (request) {
        is Request.Sign -> request.description
        is Request.Ecdh -> request.description
        is Request.Unwrap -> request.description
        else -> null
    }?.let { sanitizeText(it, MAX_DESCRIPTION_CHARS) }?.takeIf { it.isNotEmpty() }

    private companion object {
        val TIMEOUT_NANOS = TimeUnit.SECONDS.toNanos(RequestBroker.TIMEOUT_SECONDS)
    }
}

/**
 * Bridges the Rust handler thread (which must block until the user decides)
 * and [ApprovalActivity] (which drains [queue] head-first). A request that is
 * not decided within [TIMEOUT_SECONDS] resolves to [Response.Denied].
 */
object RequestBroker {
    internal const val TIMEOUT_SECONDS = 60L
    const val NOTIFICATION_ID = 2
    /** Repeats from index 0 until the request is resolved. */
    private val VIBRATION_PATTERN = longArrayOf(0, 500, 250, 500, 1200)

    /** Guards admission to [queue] against [denyWhere] sweeps. */
    private val lock = Any()
    private val _queue = MutableStateFlow<List<PendingRequest>>(emptyList())
    val queue: StateFlow<List<PendingRequest>> = _queue

    /** True while [ApprovalActivity] is resumed; then no notification is needed. */
    @Volatile
    var activityVisible: Boolean = false

    /**
     * Blocks the calling (Rust worker) thread until the user answers or the
     * request times out. A Pair is denied at once, without any UI, unless the
     * [PairingWindow] is open, no other Pair is waiting and this peer was not
     * refused in the window before. Only an admitted request counts as node
     * activity ([NodeService.busy]).
     */
    fun submit(ctx: Context, id: Long, peerId: String, hostName: String, request: Request): Response {
        val app = App.of(ctx)
        val keyLabel = when (request) {
            is Request.Sign -> request.keyId
            is Request.Ecdh -> request.keyId
            is Request.Unwrap -> request.keyId
            else -> null
        }?.let { keyId -> sanitizeText(app.keys.find(keyId)?.label ?: keyId, MAX_NAME_CHARS) }
        val pending = PendingRequest(id, peerId, hostName, request, keyLabel)
        val window = synchronized(lock) {
            val w = if (request is Request.Pair) {
                PairingWindow.admit(peerId)
                    ?.takeIf { _queue.value.none { q -> q.request is Request.Pair } }
                    ?: return Response.Denied
            } else {
                null
            }
            _queue.update { it + pending }
            w
        }
        return NodeService.busy { await(ctx, app, pending, window) }
    }

    private fun await(ctx: Context, app: App, pending: PendingRequest, window: Long?): Response {
        present(ctx, pending)
        var timedOut = false
        val response = try {
            pending.await()
        } catch (_: TimeoutException) {
            timedOut = true
            Response.Denied
        } catch (_: InterruptedException) {
            Response.Denied
        } finally {
            pending.future.complete(Response.Denied) // no-op if already decided
            _queue.update { it - pending }
            if (_queue.value.isEmpty()) clearAlert(ctx)
        }
        // A refused peer may not take the pairing slot again in this window.
        // One that took its request back does not count.
        if (window != null && response == Response.Denied) PairingWindow.refuse(pending.peerId, window)
        record(app, pending, if (timedOut) Outcome.TimedOut else outcomeOf(response))
        return response
    }

    private fun outcomeOf(response: Response): Outcome = when (response) {
        is Response.Paired, is Response.Signature, is Response.SharedSecret, is Response.FileKey -> Outcome.Approved
        Response.Denied -> Outcome.Denied
        else -> Outcome.Failed
    }

    private fun record(app: App, pending: PendingRequest, outcome: Outcome) {
        app.history.record(
            HistoryEntry(
                at = System.currentTimeMillis(),
                hostName = pending.hostName,
                peerId = pending.peerId,
                action = pending.action,
                keyLabel = pending.keyLabel.orEmpty(),
                description = pending.description,
                outcome = outcome,
            )
        )
    }

    fun complete(pending: PendingRequest, response: Response) {
        pending.future.complete(response)
    }

    /**
     * What became of a request while [submit] runs for it. False if it is not
     * queued (yet), or already decided.
     */
    fun changed(ctx: Context, id: Long, event: RequestEvent): Boolean {
        val pending = _queue.value.find { it.id == id && !it.decided } ?: return false
        when (event) {
            // It may come back; until then an approval reaches nobody.
            RequestEvent.DISCONNECTED -> Unit
            RequestEvent.RESUMED -> {
                pending.resume()
                // Its notification ends with the old time limit.
                present(ctx, pending)
            }
            // Nobody gets to see this response.
            RequestEvent.CANCELLED, RequestEvent.HOST_LOST, RequestEvent.STOPPED ->
                complete(pending, Response.Error("the request is over"))
        }
        return true
    }

    /** Denies every queued or in-flight request from [peerId], e.g. after the host was removed. */
    fun denyFrom(peerId: String) = denyWhere { it.peerId == peerId }

    /** Denies a pairing request still waiting for the user. */
    fun denyPairing() = denyWhere { it.request is Request.Pair }

    private fun denyWhere(predicate: (PendingRequest) -> Boolean) {
        synchronized(lock) {
            _queue.value.filter(predicate).forEach { complete(it, Response.Denied) }
        }
    }

    private fun clearAlert(ctx: Context) {
        ctx.getSystemService(NotificationManager::class.java).cancel(NOTIFICATION_ID)
        ctx.getSystemService(VibratorManager::class.java).defaultVibrator.cancel()
    }

    /**
     * Notification alerting alone proved unreliable (the screen turns on, but
     * nothing buzzes), so vibrate explicitly, call-style, until [clearAlert].
     * Alarm usage: the user started the operation, so it must reach them in a
     * pocket even with the ringer on silent.
     */
    private fun vibrate(ctx: Context) {
        val vibrator = ctx.getSystemService(VibratorManager::class.java).defaultVibrator
        val effect = VibrationEffect.createWaveform(VIBRATION_PATTERN, 0)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            vibrator.vibrate(effect, VibrationAttributes.createForUsage(VibrationAttributes.USAGE_ALARM))
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(effect, AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build())
        }
    }

    private fun present(ctx: Context, pending: PendingRequest) {
        if (activityVisible) return
        val intent = Intent(ctx, ApprovalActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val pi = PendingIntent.getActivity(
            ctx, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        // Pairing happens while the user is at the phone (the pairing window
        // is open), so it gets a silent channel and never vibrates.
        val (channel, text) = when (pending.request) {
            is Request.Pair ->
                App.CHANNEL_PAIRING to ctx.getString(R.string.notif_request_pair, pending.host)
            is Request.Sign ->
                App.CHANNEL_REQUESTS to ctx.getString(R.string.notif_request_sign, pending.keyLabel, pending.host)
            is Request.Ecdh, is Request.Unwrap ->
                App.CHANNEL_REQUESTS to ctx.getString(R.string.notif_request_ecdh, pending.keyLabel, pending.host)
            Request.ListKeys, Request.PushEndpoint -> return
        }
        val details = listOfNotNull(
            text,
            pending.description?.let { ctx.getString(R.string.notif_request_description, it) },
        ).joinToString("\n")
        // On a secure lock screen only this generic version is shown.
        val publicVersion = Notification.Builder(ctx, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(ctx.getString(R.string.notif_request_title))
            .build()
        // Background activity starts are blocked on modern Android; the
        // full-screen intent is what reliably brings the approval UI up.
        val notification = Notification.Builder(ctx, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(ctx.getString(R.string.notif_request_title))
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(details))
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(publicVersion)
            .setCategory(Notification.CATEGORY_CALL)
            .setContentIntent(pi)
            .setFullScreenIntent(pi, true)
            .setOngoing(true)
            .setTimeoutAfter(TIMEOUT_SECONDS * 1000)
            .build()
        ctx.getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification)
        if (pending.request !is Request.Pair) vibrate(ctx)
        try {
            ctx.startActivity(intent)
        } catch (_: Exception) {
            // Not allowed from the background; the notification covers it.
        }
    }
}
