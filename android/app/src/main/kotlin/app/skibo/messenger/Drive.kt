package app.skibo.messenger

import android.accounts.Account
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.ClearTokenRequest
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.RevokeAccessRequest
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.api.Scope
import java.security.MessageDigest

/**
 * Google's permission to keep mailbox files or private backups in Drive.
 * Google Play services ask the user and hand out tokens that last an hour;
 * Skibo never sees a password. The user is asked once, for both.
 *
 * Google knows an app by its package name and signing certificate. Its maker
 * enters both in the Google Cloud Console once (docs/google-drive.md), so no
 * key or ID is in here.
 */
class Drive(private val context: Context) {
    private var waitingScope = SCOPE
    private var waiting: ((Map<String, String>) -> Unit)? = null

    /**
     * Answers with a "token", or with an "error": "ask" (the user has to say
     * yes first), "cancelled", "unregistered" (Google does not know this app),
     * "missing" (no Google on this phone), "offline" or "failed".
     *
     * [bad] is a token Google no longer takes. With [ask], the user may be asked.
     * The token is for the mailbox, for the [backup], or for [both]. Then only
     * the backup must be granted: Skibo works without the mailbox.
     */
    fun token(activity: Activity?, account: String?, bad: String?, ask: Boolean, backup: Boolean, both: Boolean, done: (Map<String, String>) -> Unit) {
        if (GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(context) != ConnectionResult.SUCCESS) {
            return done(error("missing"))
        }
        val scopes = if (both) listOf(APP_DATA, SCOPE) else listOf(if (backup) APP_DATA else SCOPE)
        if (bad == null) return authorize(activity, account, ask, scopes, done)
        Identity.getAuthorizationClient(context).clearToken(ClearTokenRequest.builder().setToken(bad).build())
            .addOnCompleteListener { authorize(activity, account, ask, scopes, done) }
    }

    /** The first of [scopes] is the one that has to be granted. */
    private fun authorize(activity: Activity?, account: String?, ask: Boolean, scopes: List<String>, done: (Map<String, String>) -> Unit) {
        val scope = scopes.first()
        val request = AuthorizationRequest.builder().setRequestedScopes(scopes.map { Scope(it) })
        if (account != null) request.setAccount(Account(account, "com.google"))
        // Someone with two Google accounts chooses which one.
        else if (ask) request.setPrompt(AuthorizationRequest.Prompt.SELECT_ACCOUNT)
        val client = if (activity != null) Identity.getAuthorizationClient(activity) else Identity.getAuthorizationClient(context)
        client.authorize(request.build())
            .addOnSuccessListener { r ->
                val question = r.pendingIntent
                when {
                    question == null -> done(reply(r, scope))
                    !ask || activity == null -> done(error("ask"))
                    else -> {
                        if (waiting != null) return@addOnSuccessListener done(error("cancelled"))
                        waitingScope = scope
                        waiting = done
                        try {
                            @Suppress("DEPRECATION")
                            activity.startIntentSenderForResult(question.intentSender, REQUEST, null, 0, 0, 0)
                        } catch (e: Exception) {
                            waiting = null
                            done(reason(e))
                        }
                    }
                }
            }
            .addOnFailureListener { done(reason(it)) }
    }

    /** The user answered Google's question. */
    fun onResult(data: Intent?) {
        val done = waiting.also { waiting = null } ?: return
        if (data == null) return done(error("cancelled"))
        done(
            try {
                reply(Identity.getAuthorizationClient(context).getAuthorizationResultFromIntent(data), waitingScope)
            } catch (e: Exception) {
                reason(e)
            }
        )
    }

    /** Gives the permission back: Google then no longer lists Skibo. */
    fun revoke(account: String, done: () -> Unit) {
        val request = RevokeAccessRequest.builder()
            .setAccount(Account(account, "com.google"))
            .setScopes(listOf(Scope(SCOPE), Scope(APP_DATA)))
            .build()
        Identity.getAuthorizationClient(context).revokeAccess(request).addOnCompleteListener { done() }
    }

    private fun reply(r: AuthorizationResult, scope: String): Map<String, String> {
        val token = r.accessToken
        return when {
            // The box for Drive was left empty.
            scope !in r.grantedScopes -> error("denied")
            token == null -> error("failed")
            else -> mapOf("token" to token)
        }
    }

    private fun reason(e: Exception): Map<String, String> {
        val code = (e as? ApiException)?.statusCode
        // Play services sometimes wraps UNREGISTERED_ON_API_CONSOLE in
        // INTERNAL_ERROR (8). A bare 8 can also mean a transient failure.
        val message = e.message.orEmpty()
        val more = Regex("\\[(\\d+)]").find(message)?.groupValues?.get(1)
        val why = when {
            code == CommonStatusCodes.DEVELOPER_ERROR || more == "28444" ||
                message.contains("UNREGISTERED_ON_API_CONSOLE", ignoreCase = true) -> "unregistered"
            code == CommonStatusCodes.NETWORK_ERROR || code == CommonStatusCodes.TIMEOUT -> "offline"
            code == CommonStatusCodes.CANCELED -> "cancelled"
            else -> "failed"
        }
        // Never forward an exception message. It may include account data.
        val status = listOfNotNull(code?.toString(), more).distinct().joinToString("/")
        Log.w("Skibo", "Google Drive authorization: $why $status")
        val result = error(why) + mapOf("code" to status)
        if (why != "unregistered" && code != CommonStatusCodes.INTERNAL_ERROR) return result
        return result + mapOf("package" to context.packageName, "sha1" to signerFingerprint())
    }

    /** OAuth registers the installed signer, which can differ from the local
     * build key. Only the public certificate fingerprint is displayed. */
    @Suppress("DEPRECATION")
    private fun signerFingerprint(): String = runCatching {
        val pm = context.packageManager
        val name = context.packageName
        val signatures = if (Build.VERSION.SDK_INT >= 28) {
            pm.getPackageInfo(name, PackageManager.GET_SIGNING_CERTIFICATES).signingInfo?.apkContentsSigners
        } else {
            pm.getPackageInfo(name, PackageManager.GET_SIGNATURES).signatures
        }
        val certificate = requireNotNull(signatures?.firstOrNull()).toByteArray()
        MessageDigest.getInstance("SHA-1").digest(certificate).joinToString(":") { "%02X".format(it) }
    }.getOrDefault("")

    private fun error(why: String) = mapOf("error" to why)

    companion object {
        const val REQUEST = 7305
        private const val APP_DATA = "https://www.googleapis.com/auth/drive.appdata"
        private const val SCOPE = "https://www.googleapis.com/auth/drive.file"
    }
}
