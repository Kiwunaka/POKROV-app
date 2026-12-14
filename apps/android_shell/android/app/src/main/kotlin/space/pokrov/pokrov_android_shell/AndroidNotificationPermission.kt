package space.pokrov.pokrov_android_shell

import android.content.Context

internal object AndroidNotificationPermissionStore {
    private const val PREFERENCES_NAME = "pokrov_notification_permission"
    private const val KEY_ASKED = "asked"

    fun wasAsked(context: Context): Boolean =
        context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_ASKED, false)

    fun markAsked(context: Context) {
        context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_ASKED, true)
            .apply()
    }
}
