package com.learnward.app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.nio.file.Files

/**
 * Pure confinement validator for Android recovery export sharing (`docs/27 §5.2, §6.5`,
 * `Q3`, `C1-I19`, `C1-32`, `R44-03`).
 *
 * Accepts ONLY regular, non-symlink, readable, non-empty files directly inside
 * `<cacheDir>/exports/ready/` with safe opaque ASCII filenames.
 */
object RecoveryExportPathValidator {
    private val SAFE_OPAQUE_FILENAME = Regex("^[a-zA-Z0-9._-]{1,120}$")
    private val ALLOWED_MIME_TYPES = setOf("application/zip", "application/json")

    fun isAllowedMimeType(mimeType: String?): Boolean {
        return mimeType != null && ALLOWED_MIME_TYPES.contains(mimeType.trim())
    }

    fun sanitizeSubject(rawSubject: String?): String {
        val cleaned = rawSubject?.replace(Regex("[\\r\\n\\u0000]"), " ")?.trim().orEmpty()
        if (cleaned.isEmpty()) {
            return "LearnWard Export"
        }
        return if (cleaned.length > 120) cleaned.substring(0, 120) else cleaned
    }

    fun validateConfinedReadyFile(cacheDir: File, rawPath: String?): File? {
        if (rawPath.isNullOrBlank() || rawPath.contains('\u0000')) {
            return null
        }

        val readyRoot = File(File(cacheDir, "exports"), "ready")
        val canonicalReadyRoot: File = try {
            readyRoot.canonicalFile
        } catch (_: IOException) {
            return null
        }
        if (!canonicalReadyRoot.exists() || !canonicalReadyRoot.isDirectory) {
            return null
        }

        val rawFile = File(rawPath.trim())
        val name = rawFile.name
        if (!SAFE_OPAQUE_FILENAME.matches(name) || name.startsWith(".") || name.contains("..")) {
            return null
        }

        // Reject symbolic links on the target file and intermediate exports/ready segments.
        if (isSymbolicLinkCompat(rawFile)) {
            return null
        }
        val rawParent = rawFile.parentFile ?: return null
        if (isSymbolicLinkCompat(rawParent)) {
            return null
        }
        val rawGrandParent = rawParent.parentFile ?: return null
        if (isSymbolicLinkCompat(rawGrandParent)) {
            return null
        }

        val canonicalTarget: File = try {
            rawFile.canonicalFile
        } catch (_: IOException) {
            return null
        }

        // Strict direct-child confinement inside canonical `<cacheDir>/exports/ready/`.
        val canonicalParent = canonicalTarget.parentFile ?: return null
        if (canonicalParent != canonicalReadyRoot) {
            return null
        }
        if (canonicalTarget.name != name) {
            return null
        }

        // Verify regular, readable, non-empty file.
        if (!canonicalTarget.exists() || !canonicalTarget.isFile || !canonicalTarget.canRead()) {
            return null
        }
        if (canonicalTarget.length() <= 0L) {
            return null
        }

        return canonicalTarget
    }

    private fun isSymbolicLinkCompat(file: File): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                if (Files.isSymbolicLink(file.toPath())) {
                    return true
                }
            } catch (_: Exception) {
                return true
            }
        }
        return try {
            val parentCanon = file.parentFile?.canonicalFile ?: return true
            val fileInCanonParent = File(parentCanon, file.name)
            fileInCanonParent.canonicalFile != fileInCanonParent.absoluteFile
        } catch (_: IOException) {
            true
        }
    }
}

/**
 * Native Android MethodChannel handler for Slice 4C-1 scoped export sharing
 * (`MethodChannel('com.learnward.app/recovery_export_share')`).
 *
 * - Strictly validates file confinement under `cacheDir/exports/ready/`.
 * - Issues narrowly scoped `FileProvider` content URIs with
 *   `FLAG_GRANT_READ_URI_PERMISSION` only.
 * - Tracks every active granted URI through [RecoveryGrantRevocationCoordinator]
 *   and reports verifiable, redacted revocation outcomes (`R48-01`).
 * - Retains any failed URIs for subsequent revocation retries and never claims
 *   success when OS revocation fails.
 * - Never includes PII, tokens, raw URIs, or raw paths in intents or diagnostics.
 */
class RecoveryExportShareHandler(
    private var activity: Activity?,
    private val appContext: Context,
    uriRevoker: (Uri) -> Unit = { uri ->
        appContext.revokeUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
    },
    private val fileUriResolver: (Context, String, File) -> Uri = { ctx, authority, file ->
        FileProvider.getUriForFile(ctx, authority, file)
    },
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "com.learnward.app/recovery_export_share"
        const val REQUEST_CODE_SHARE_EXPORT = 44031
    }

    private var channel: MethodChannel? = null
    private val lock = Any()
    private val grantCoordinator = RecoveryGrantRevocationCoordinator(uriRevoker)
    private var pendingShareResult: MethodChannel.Result? = null
    private var pendingShareRevoked: Boolean = false
    private var lastRevocationOutcome: RecoveryGrantRevocationResult? = null

    internal fun hasAttachedActivity(): Boolean = synchronized(lock) {
        val current = activity
        current != null && !current.isFinishing && !current.isDestroyed
    }

    internal fun hasActiveChannel(): Boolean = synchronized(lock) {
        channel != null
    }

    internal fun trackedGrantCount(): Int = grantCoordinator.trackedCount()

    /**
     * Registers (or replaces) the `MethodChannel` binding without tearing down
     * the live [Activity] reference (`R48-02`).
     *
     * - Initial `attach(messenger)` preserves the [Activity] supplied at
     *   construction if it is still live.
     * - Reattachment / engine replacement unregisters the prior channel and
     *   revokes prior-engine active grants/pending callbacks while keeping the
     *   live [Activity] (or binding [newActivity] if supplied).
     * - Never binds or silently reuses a finishing or destroyed [Activity].
     */
    fun attach(messenger: BinaryMessenger, newActivity: Activity? = null) {
        val previousChannel: MethodChannel?
        synchronized(lock) {
            previousChannel = channel
            channel = null

            val candidate = newActivity ?: activity
            activity = if (candidate != null && !candidate.isFinishing && !candidate.isDestroyed) {
                candidate
            } else {
                null
            }
        }

        if (previousChannel != null) {
            previousChannel.setMethodCallHandler(null)
            revokeAllActiveGrantsInternal(failPendingAsScopeInvalidated = true)
        }

        val methodChannel = MethodChannel(messenger, CHANNEL_NAME)
        methodChannel.setMethodCallHandler(this)
        synchronized(lock) {
            channel = methodChannel
        }
    }

    /**
     * Genuine lifecycle teardown (`cleanUpFlutterEngine` / `onDestroy`).
     *
     * Unregisters the `MethodChannel`, revokes tracked URI grants (retaining
     * any failed URIs per `R48-01`), completes any pending share callback
     * truthfully, and clears the [Activity] reference so no stale reference is
     * retained.
     */
    fun detach() {
        val previousChannel: MethodChannel?
        synchronized(lock) {
            previousChannel = channel
            channel = null
            activity = null
        }
        previousChannel?.setMethodCallHandler(null)
        revokeAllActiveGrantsInternal(failPendingAsScopeInvalidated = true)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "shareExportFile" -> handleShareExportFile(call, result)
            "revokeActiveGrantsAndPurge" -> handleRevokeActiveGrantsAndPurge(result)
            else -> result.notImplemented()
        }
    }

    @Suppress("DEPRECATION")
    private fun handleShareExportFile(call: MethodCall, result: MethodChannel.Result) {
        val hostActivity = synchronized(lock) { activity }
        if (hostActivity == null || hostActivity.isFinishing || hostActivity.isDestroyed) {
            result.error("ACTIVITY_UNAVAILABLE", "No active Activity to present share chooser.", null)
            return
        }

        val filePath = call.argument<String>("filePath")
        val mimeType = call.argument<String>("mimeType")
        val subject = RecoveryExportPathValidator.sanitizeSubject(call.argument<String>("subject"))

        if (!RecoveryExportPathValidator.isAllowedMimeType(mimeType)) {
            result.error("INVALID_MIME_TYPE", "Unsupported export MIME type.", null)
            return
        }

        val validatedFile = RecoveryExportPathValidator.validateConfinedReadyFile(
            cacheDir = appContext.cacheDir,
            rawPath = filePath,
        )
        if (validatedFile == null) {
            result.error(
                "INVALID_EXPORT_PATH",
                "Export file is missing, invalid, or outside cacheDir/exports/ready/ confinement.",
                null,
            )
            return
        }

        val authority = "${appContext.packageName}.recovery_export_provider"
        val contentUri: Uri = try {
            fileUriResolver(appContext, authority, validatedFile)
        } catch (_: IllegalArgumentException) {
            result.error(
                "FILE_PROVIDER_REJECTED",
                "Export file path was rejected by FileProvider confinement.",
                null,
            )
            return
        }

        synchronized(lock) {
            if (pendingShareResult != null) {
                result.error("SHARE_IN_PROGRESS", "Another export share sheet is already active.", null)
                return
            }
            pendingShareResult = result
            pendingShareRevoked = false
            lastRevocationOutcome = null
            grantCoordinator.track(contentUri)
        }

        val sendIntent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType!!.trim()
            putExtra(Intent.EXTRA_STREAM, contentUri)
            putExtra(Intent.EXTRA_SUBJECT, subject)
            clipData = ClipData.newRawUri(subject, contentUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }

        val chooserIntent = Intent.createChooser(sendIntent, subject).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }

        try {
            hostActivity.startActivityForResult(chooserIntent, REQUEST_CODE_SHARE_EXPORT)
        } catch (_: ActivityNotFoundException) {
            // If single-URI revocation fails, grant remains tracked for retry.
            grantCoordinator.revokeSingle(contentUri)
            val callback = clearPendingResult()
            callback?.success(
                mapOf(
                    "status" to "unsupported",
                    "reason" to "No compatible share target is installed on this device.",
                ),
            )
        } catch (_: Exception) {
            // If single-URI revocation fails, grant remains tracked for retry.
            grantCoordinator.revokeSingle(contentUri)
            val callback = clearPendingResult()
            callback?.error(
                "SHARE_LAUNCH_FAILED",
                "Failed to present Android share chooser.",
                null,
            )
        }
    }

    private fun handleRevokeActiveGrantsAndPurge(result: MethodChannel.Result) {
        val outcome = revokeAllActiveGrantsInternal(failPendingAsScopeInvalidated = true)
        result.success(outcome.toChannelMap())
    }

    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != REQUEST_CODE_SHARE_EXPORT) {
            return false
        }
        val wasRevoked: Boolean
        val outcomeSnapshot: RecoveryGrantRevocationResult?
        val callback: MethodChannel.Result?
        synchronized(lock) {
            wasRevoked = pendingShareRevoked
            outcomeSnapshot = lastRevocationOutcome
            callback = pendingShareResult
            pendingShareResult = null
            pendingShareRevoked = false
            lastRevocationOutcome = null
        }
        if (callback == null) {
            return true
        }
        if (wasRevoked) {
            val payload = if (outcomeSnapshot != null) {
                RecoveryGrantRevocationCoordinator.buildScopeInvalidatedSharePayload(outcomeSnapshot)
            } else {
                mapOf(
                    "status" to "blocked_scope_invalidated",
                    "revocationOk" to false,
                    "reason" to "Scope changed while share chooser was active; URI grant revocation status unverified.",
                )
            }
            callback.success(payload)
            return true
        }
        val status = if (resultCode == Activity.RESULT_OK) "shared" else "dismissed"
        callback.success(
            mapOf(
                "status" to status,
            ),
        )
        return true
    }

    private fun clearPendingResult(): MethodChannel.Result? {
        synchronized(lock) {
            val cb = pendingShareResult
            pendingShareResult = null
            pendingShareRevoked = false
            lastRevocationOutcome = null
            return cb
        }
    }

    private fun revokeAllActiveGrantsInternal(
        failPendingAsScopeInvalidated: Boolean,
    ): RecoveryGrantRevocationResult {
        val pendingCallback: MethodChannel.Result?
        synchronized(lock) {
            if (failPendingAsScopeInvalidated && pendingShareResult != null) {
                pendingShareRevoked = true
                pendingCallback = pendingShareResult
                pendingShareResult = null
            } else {
                pendingCallback = null
            }
        }

        val outcome = grantCoordinator.revokeAllTracked()

        synchronized(lock) {
            if (failPendingAsScopeInvalidated) {
                lastRevocationOutcome = outcome
            }
        }

        pendingCallback?.success(
            RecoveryGrantRevocationCoordinator.buildScopeInvalidatedSharePayload(outcome),
        )
        return outcome
    }
}
