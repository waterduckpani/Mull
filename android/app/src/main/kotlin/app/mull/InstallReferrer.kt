package app.mull

import android.content.Context
import com.android.installreferrer.api.InstallReferrerClient
import com.android.installreferrer.api.InstallReferrerStateListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * The Play referrer, handed to Dart once. A Mull link's "Get it on Google
 * Play" carries the link's code as `i=<code>`, so an install that came from a
 * link lands in the group without a second tap. Read on the first launch and
 * never again; Play forgets it after that anyway.
 */
object InstallReferrer {
    private const val TAKEN = "referrer_taken"

    fun attach(messenger: BinaryMessenger, context: Context) {
        MethodChannel(messenger, "mull/referrer").setMethodCallHandler { call, result ->
            if (call.method != "take") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val prefs = context.getSharedPreferences("mull_push", Context.MODE_PRIVATE)
            if (prefs.getBoolean(TAKEN, false)) {
                result.success(null)
                return@setMethodCallHandler
            }
            val client = InstallReferrerClient.newBuilder(context).build()
            var answered = false
            fun answer(referrer: String?) {
                if (answered) return
                answered = true
                try { client.endConnection() } catch (_: Exception) {}
                result.success(referrer)
            }
            try {
                client.startConnection(object : InstallReferrerStateListener {
                    override fun onInstallReferrerSetupFinished(code: Int) {
                        when (code) {
                            InstallReferrerClient.InstallReferrerResponse.OK -> {
                                val referrer = try { client.installReferrer.installReferrer } catch (_: Exception) { null }
                                prefs.edit().putBoolean(TAKEN, true).apply()
                                answer(referrer)
                            }
                            InstallReferrerClient.InstallReferrerResponse.FEATURE_NOT_SUPPORTED -> {
                                prefs.edit().putBoolean(TAKEN, true).apply()
                                answer(null)
                            }
                            // Play not reachable right now: ask again next launch.
                            else -> answer(null)
                        }
                    }

                    override fun onInstallReferrerServiceDisconnected() = answer(null)
                })
            } catch (_: Exception) {
                answer(null)
            }
        }
    }
}
