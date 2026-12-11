package space.pokrov.pokrov_android_shell

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.huawei.agconnect.config.AGConnectServicesConfig
import com.huawei.hms.aaid.HmsInstanceId
import com.huawei.hms.api.HuaweiApiAvailability
import com.huawei.hms.push.HmsMessageService
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlin.concurrent.thread

internal class AndroidPushBridge(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "space.pokrov/client_notices")
    private var pendingTarget: String? = null
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            channel.invokeMethod("changed", null)
        }
    }

    init {
        ContextCompat.registerReceiver(activity, receiver, IntentFilter(PUSH_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            activity.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel("pokrov_notices", "Новости и подписка POKROV", NotificationManager.IMPORTANCE_DEFAULT),
            )
        }
        acceptIntent(activity.intent)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(mapOf("available" to (provider() != null), "enabled" to enabled()))
                "enable" -> {
                    enable()
                    result.success(null)
                }
                "registration" -> registration(result)
                "takeTarget" -> {
                    result.success(pendingTarget)
                    pendingTarget = null
                }
                else -> result.notImplemented()
            }
        }
    }

    fun acceptIntent(intent: Intent?) {
        val uri = intent?.data
        val target = when {
            uri?.scheme == "pokrov" && uri.host == "notification" -> uri.pathSegments.singleOrNull()
            intent?.getStringExtra("pokrov_notice") != null -> intent.getStringExtra("pokrov_target")
            else -> null
        }
        if (target != null && target in setOf("inbox", "renew", "servers")) {
            pendingTarget = target
            channel.invokeMethod("changed", null)
        }
    }

    fun permissionChanged(requestCode: Int) {
        if (requestCode == NOTICE_PERMISSION_REQUEST) channel.invokeMethod("changed", null)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        activity.unregisterReceiver(receiver)
    }

    private fun enabled(): Boolean = NotificationManagerCompat.from(activity).areNotificationsEnabled()

    private fun provider(): String? {
        if (FirebaseApp.getApps(activity).isNotEmpty() &&
            GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(activity) == ConnectionResult.SUCCESS
        ) return "fcm"
        if (!huaweiAppId().isNullOrBlank() &&
            HuaweiApiAvailability.getInstance().isHuaweiMobileServicesAvailable(activity) == ConnectionResult.SUCCESS
        ) return "hms"
        return null
    }

    private fun huaweiAppId(): String? = AGConnectServicesConfig.fromContext(activity).getString("client/app_id")

    private fun registration(result: MethodChannel.Result) {
        if (!enabled()) {
            result.success(null)
            return
        }
        when (provider()) {
            "fcm" -> FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
                result.success(if (task.isSuccessful) registrationValue("fcm", task.result) else null)
            }
            "hms" -> thread(name = "pokrov-hms-token") {
                val context = activity.applicationContext
                val token = runCatching {
                    HmsInstanceId.getInstance(context).getToken(huaweiAppId(), "HCM")
                }.getOrNull()?.takeIf(String::isNotBlank) ?: tokenPreferences(context).getString("hms", null)
                activity.runOnUiThread { result.success(registrationValue("hms", token)) }
            }
            else -> result.success(null)
        }
    }

    private fun registrationValue(provider: String, token: String?) =
        token?.takeIf(String::isNotBlank)?.let { mapOf("provider" to provider, "token" to it) }

    private fun enable() {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            (!AndroidNotificationPermissionStore.wasAsked(activity) ||
                activity.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS))
        ) {
            AndroidNotificationPermissionStore.markAsked(activity)
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTICE_PERMISSION_REQUEST)
        } else {
            val settings = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null))
            }
            activity.startActivity(settings)
        }
    }
}

private const val NOTICE_PERMISSION_REQUEST = 7406
private const val PUSH_CHANGED = "space.pokrov.android.PUSH_CHANGED"

private fun notifyPushChanged(context: Context) {
    context.sendBroadcast(Intent(PUSH_CHANGED).setPackage(context.packageName))
}

private fun tokenPreferences(context: Context) =
    context.getSharedPreferences("pokrov_push_registration", Context.MODE_PRIVATE)

class PokrovFirebaseMessages : FirebaseMessagingService() {
    override fun onNewToken(token: String) = notifyPushChanged(this)
    override fun onMessageReceived(message: com.google.firebase.messaging.RemoteMessage) = notifyPushChanged(this)
}

class PokrovHuaweiMessages : HmsMessageService() {
    override fun onNewToken(token: String?) = saveToken(token)
    override fun onNewToken(token: String?, bundle: Bundle?) = saveToken(token)
    override fun onMessageReceived(message: com.huawei.hms.push.RemoteMessage?) = notifyPushChanged(this)

    private fun saveToken(token: String?) {
        if (token.isNullOrBlank()) return
        tokenPreferences(this).edit().putString("hms", token).apply()
        notifyPushChanged(this)
    }
}
