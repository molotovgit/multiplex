package io.github.molotovgit.multiplex

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * A notification per request a companion computer waits on (Claude's
 * question, a permission prompt, a root request), drawn as Flutter says
 * (`lib/companion/companion_notices.dart`): Flutter decides the text and
 * the buttons, and takes the notification back once the request is
 * answered anywhere.
 *
 * Buttons that answer work only from Android 12 on, where Android can ask
 * for the phone's unlock first (setAuthenticationRequired); older phones
 * get the "Open" button and the tap only. A pressed button goes to
 * Flutter, which answers the exact request it was shown for, if that
 * still waits. When the app is not running there is no Flutter to answer
 * with: the notification then says to open the app, and a tap opens the
 * inbox.
 */
object CompanionNotices {
    private const val CHANNEL = "multiplex/companion-notices"
    private const val CHANNEL_ID = "companion-requests"
    private const val ID = 9
    const val ACTION_ANSWER = "io.github.molotovgit.multiplex.COMPANION_ANSWER"
    const val ACTION_OPEN_INBOX = "io.github.molotovgit.multiplex.OPEN_INBOX"
    const val ACTION_OPEN_AI = "io.github.molotovgit.multiplex.OPEN_AI"
    private const val FINISHED_CHANNEL_ID = "ai-finished"
    private const val ASKS_CHANNEL_ID = "ai-asks"
    private const val FINISHED_ID = 10

    /** What a tap on a finished AI's notification hands the app. */
    val AI_FIELDS = listOf("hostId", "sessionId", "agent", "cwd", "title", "body")
    const val KEY_REPLY = "reply"
    private val FIELDS = listOf("tag", "requestId", "hostId", "version", "key")

    private var channel: MethodChannel? = null

    /** Registered once on the app's engine (see AppEngine), which outlives the screen. */
    fun register(messenger: BinaryMessenger, app: Context) {
        channel = MethodChannel(messenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "post" -> post(app, call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                    "finished" -> finished(app, call.arguments as? Map<*, *> ?: emptyMap<String, Any>())
                    "note" -> note(app, call.argument<String>("tag") ?: "", call.argument<String>("title") ?: "", call.argument<String>("body") ?: "")
                    "withdraw" -> manager(app).cancel(call.argument<String>("tag") ?: "", ID)
                    "clear" -> clear(app)
                    "askPermission" -> AppEngine.activity.get()?.let(::askPermission)
                    "soundSettings" -> soundSettings(app)
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            }
        }
    }

    private fun manager(app: Context): NotificationManager {
        val manager = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(CHANNEL_ID, "Your AI needs you", NotificationManager.IMPORTANCE_HIGH)
        channel.description = "When the AI on one of your computers waits for an answer. Shown on top of the screen, so it can be answered there."
        manager.createNotificationChannel(channel)
        return manager
    }

    /** Android's own page for this channel, where its sound (and only Multiplex's) is picked. */
    private fun soundSettings(app: Context) {
        manager(app)
        val intent = Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, app.packageName)
            .putExtra(Settings.EXTRA_CHANNEL_ID, CHANNEL_ID)
        val activity = AppEngine.activity.get()
        if (activity != null) activity.startActivity(intent) else app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    private fun builder(app: Context, title: String): Notification.Builder =
        Notification.Builder(app, CHANNEL_ID).setSmallIcon(R.drawable.ic_stat_connected).setContentTitle(title)
            // The answers are the AI's own choices: no "Good question" chips
            // that the system makes up and would send as the answer.
            .apply { if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) setAllowSystemGeneratedContextualActions(false) }

    /** Opens the app on its inbox (MainActivity hands it to Flutter, behind the app lock). */
    private fun opensInbox(app: Context, tag: String): PendingIntent {
        val intent = Intent(app, MainActivity::class.java)
            .setAction(ACTION_OPEN_INBOX)
            // Told apart by this: extras alone do not make two intents differ.
            .setData(Uri.parse("multiplex-inbox://open/" + Uri.encode(tag)))
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        return PendingIntent.getActivity(app, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    private fun answers(app: Context, args: Map<*, *>, key: String, reply: Boolean): PendingIntent {
        val tag = args["tag"] as? String ?: ""
        val intent = Intent(app, CompanionAnswerReceiver::class.java)
            .setAction(ACTION_ANSWER)
            .setData(Uri.parse("multiplex-companion://answer/" + Uri.encode(tag) + "/" + Uri.encode(key)))
        for (field in FIELDS) intent.putExtra(field, if (field == "key") key else args[field] as? String ?: "")
        // Android writes a typed reply into the intent, so that one must be changeable.
        val change = if (reply) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE
        return PendingIntent.getBroadcast(app, 0, intent, change or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    private fun post(app: Context, args: Map<*, *>) {
        val tag = args["tag"] as? String ?: return
        val title = args["title"] as? String ?: ""
        val body = args["body"] as? String ?: ""
        val builder = builder(app, title)
            .setContentText(body.substringBefore('\n'))
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(opensInbox(app, tag))
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_MESSAGE)
            // On a locked screen only that the AI waits, unless the owner lets
            // notifications show their content there.
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(builder(app, "Your AI needs you").build())
        for (one in (args["actions"] as? List<*>).orEmpty()) {
            val action = one as? Map<*, *> ?: continue
            val key = action["key"] as? String ?: continue
            val label = action["label"] as? String ?: continue
            if (key == "open") {
                builder.addAction(Notification.Action.Builder(null, label, opensInbox(app, tag)).build())
                continue
            }
            // An answer may approve a command: only where Android can ask for the unlock first.
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) continue
            val reply = action["reply"] == true
            val made = Notification.Action.Builder(null, label, answers(app, args, key, reply))
                .setAuthenticationRequired(action["unlock"] != false)
                .setAllowGeneratedReplies(false)
            if (reply) made.addRemoteInput(RemoteInput.Builder(KEY_REPLY).setLabel(label).build())
            builder.addAction(made.build())
        }
        show(app, tag, builder.build())
    }

    /**
     * An AI finished its turn (its reply), or waits on a choice in its
     * terminal ([asks]: the question and its choices): one notification per
     * session, a newer one replaces it. A tap opens that AI's terminal.
     */
    private fun finished(app: Context, args: Map<*, *>) {
        val tag = args["tag"] as? String ?: return
        val title = args["title"] as? String ?: ""
        val body = args["body"] as? String ?: ""
        val asks = args["asks"] as? Boolean ?: false
        val manager = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channelId = if (asks) ASKS_CHANNEL_ID else FINISHED_CHANNEL_ID
        val channel = if (asks) {
            NotificationChannel(ASKS_CHANNEL_ID, "AI asks you", NotificationManager.IMPORTANCE_HIGH).apply {
                description = "When the AI on one of your computers offers choices or wants a permission. A tap opens its terminal, where you pick."
            }
        } else {
            NotificationChannel(FINISHED_CHANNEL_ID, "AI finished", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "When the AI on one of your computers finishes and waits for you. A tap opens it."
            }
        }
        manager.createNotificationChannel(channel)
        val intent = Intent(app, MainActivity::class.java)
            .setAction(ACTION_OPEN_AI)
            .setData(Uri.parse("multiplex-ai://open/" + Uri.encode(tag)))
            .putExtra(ConnectToken.EXTRA, ConnectToken.get(app))
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        for (field in AI_FIELDS) intent.putExtra(field, args[field] as? String ?: "")
        val open = PendingIntent.getActivity(app, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        fun base(text: String) = Notification.Builder(app, channelId)
            .setSmallIcon(R.drawable.ic_stat_connected)
            .setContentTitle(text)
            .setSubText(args["machine"] as? String ?: "")
        val notification = base(title)
            .setContentText(body.lineSequence().firstOrNull { it.isNotBlank() } ?: "")
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setCategory(Notification.CATEGORY_MESSAGE)
            // On a locked screen only that it finished or asks, unless the
            // owner lets notifications show their content there.
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(base(if (asks) "Your AI asks you" else "Your AI finished").setContentIntent(open).build())
            .build()
        try {
            manager.notify(tag, FINISHED_ID, notification)
        } catch (e: SecurityException) {
            // Notifications are turned off for the app.
        }
    }

    /** A plain notification under [tag]: no buttons, a tap opens the inbox. */
    fun note(app: Context, tag: String, title: String, body: String) {
        show(
            app, tag,
            builder(app, title)
                .setContentText(body)
                .setStyle(Notification.BigTextStyle().bigText(body))
                .setContentIntent(opensInbox(app, tag))
                .setAutoCancel(true)
                .setOnlyAlertOnce(true)
                .build(),
        )
    }

    private fun show(app: Context, tag: String, notification: Notification) {
        try {
            manager(app).notify(tag, ID, notification)
        } catch (e: SecurityException) {
            // Notifications are turned off for the app.
        }
    }

    private fun clear(app: Context) {
        val manager = manager(app)
        for (shown in manager.activeNotifications) {
            if (shown.id == ID) manager.cancel(shown.tag, ID)
        }
    }

    private fun askPermission(activity: Activity) {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            activity.requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 2)
        }
    }

    /** A button was pressed: Flutter answers, or (no Flutter running) the notification says to open the app. */
    fun answered(app: Context, intent: Intent) {
        val tag = intent.getStringExtra("tag") ?: return
        val args = HashMap<String, String>()
        for (field in FIELDS) args[field] = intent.getStringExtra(field) ?: return
        RemoteInput.getResultsFromIntent(intent)?.getCharSequence(KEY_REPLY)?.let { args["text"] = it.toString() }
        val notSent = { note(app, tag, "Open Multiplex to answer", "Multiplex was not running, so nothing was sent. Tap to open it.") }
        val flutter = channel ?: return notSent()
        flutter.invokeMethod("answer", args, object : MethodChannel.Result {
            override fun success(result: Any?) {}
            override fun error(code: String, message: String?, details: Any?) = notSent()
            override fun notImplemented() = notSent()
        })
    }
}

/** A button of a companion request's notification was pressed, or a reply typed into it. */
class CompanionAnswerReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == CompanionNotices.ACTION_ANSWER) CompanionNotices.answered(context.applicationContext, intent)
    }
}
