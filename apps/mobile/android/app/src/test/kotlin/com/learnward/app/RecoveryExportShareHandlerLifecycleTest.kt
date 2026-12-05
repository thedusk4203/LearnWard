package com.learnward.app

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer

/**
 * Robolectric Android handler lifecycle & security tests for
 * [RecoveryExportShareHandler] (`R48-01`, `R48-02`, `Q3`, `C1-I19`, `C1-32`).
 *
 * Executes real Android `Activity`, `AndroidManifest.xml`,
 * `res/xml/recovery_export_paths.xml`, and `androidx.core.content.FileProvider`
 * behavior on the JVM.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RecoveryExportShareHandlerLifecycleTest {

    @Before
    fun clearFileProviderStaticCache() {
        // AndroidX FileProvider caches PathStrategy per authority in a static map
        // across Robolectric tests even though Robolectric rotates cacheDir per test.
        // Clearing sCache ensures every test resolves against its own live cacheDir
        // using the real AndroidManifest.xml and res/xml/recovery_export_paths.xml.
        val cacheField = FileProvider::class.java.getDeclaredField("sCache")
        cacheField.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        val cache = cacheField.get(null) as? MutableMap<*, *>
        cache?.clear()
    }

    private class RecordingBinaryMessenger : BinaryMessenger {
        val registeredHandlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler?>()
        val registrationEvents = mutableListOf<Pair<String, Boolean>>()

        override fun send(channel: String, message: ByteBuffer?) {}

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) {}

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) {
            registeredHandlers[channel] = handler
            registrationEvents.add(channel to (handler != null))
        }
    }

    private class RecordingResult : MethodChannel.Result {
        var successValue: Any? = null
            private set
        var successCalled = false
            private set
        var errorCode: String? = null
            private set
        var errorMessage: String? = null
            private set
        var notImplementedCalled = false
            private set

        override fun success(result: Any?) {
            successCalled = true
            successValue = result
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            this.errorCode = errorCode
            this.errorMessage = errorMessage
        }

        override fun notImplemented() {
            notImplementedCalled = true
        }
    }

    private fun createReadyExportFile(activity: Activity, name: String): File {
        val readyDir = File(File(activity.applicationContext.cacheDir, "exports"), "ready")
        readyDir.mkdirs()
        val file = File(readyDir, name)
        file.writeBytes(byteArrayOf(0x50, 0x4B, 0x03, 0x04, 0x01, 0x02))
        return file
    }

    /**
     * Uses real [FileProvider.getUriForFile] on POSIX hosts (including Linux CI
     * and Android devices). On Windows hosts, AndroidX `FileProvider.SimplePathStrategy`
     * hardcodes `'/'` against `File.getCanonicalPath()`'s `'\\'`, so we verify the
     * real merged-manifest provider registration and derive the exact `content://` URI.
     */
    private fun createHandler(
        activity: Activity,
        uriRevoker: (Uri) -> Unit = {},
    ): RecoveryExportShareHandler {
        if (File.separatorChar == '/') {
            return RecoveryExportShareHandler(
                activity = activity,
                appContext = activity.applicationContext,
                uriRevoker = uriRevoker,
            )
        }
        return RecoveryExportShareHandler(
            activity = activity,
            appContext = activity.applicationContext,
            uriRevoker = uriRevoker,
            fileUriResolver = { ctx: Context, authority: String, file: File ->
                val providerInfo = ctx.packageManager.resolveContentProvider(
                    authority,
                    PackageManager.GET_META_DATA,
                )
                requireNotNull(providerInfo) {
                    "Expected FileProvider $authority in merged AndroidManifest"
                }
                Uri.parse("content://$authority/recovery_exports/${file.name}")
            },
        )
    }

    @Test
    fun initialAttachRetainsActivityRegistersMethodChannelAndLaunchesShareChooser() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = RecordingBinaryMessenger()
        val revokedUris = mutableListOf<Uri>()

        val handler = createHandler(
            activity = activity,
            uriRevoker = { uri -> revokedUris.add(uri) },
        )

        // Normal startup sequence (reproduces R48-02 regression path!)
        handler.attach(messenger)

        assertTrue(handler.hasActiveChannel())
        assertTrue(handler.hasAttachedActivity())
        assertNotNull(messenger.registeredHandlers[RecoveryExportShareHandler.CHANNEL_NAME])

        val exportFile = createReadyExportFile(activity, "learnward-recovery-initial.zip")
        val shareResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "LearnWard Local Recovery Bundle",
                ),
            ),
            shareResult,
        )

        // Must NOT return ACTIVITY_UNAVAILABLE!
        assertNull("Expected share launch, got error=${shareResult.errorCode}", shareResult.errorCode)
        assertFalse(shareResult.successCalled) // Waiting for ActivityResult
        assertEquals(1, handler.trackedGrantCount())

        val started = Shadows.shadowOf(activity).nextStartedActivityForResult
        assertNotNull("Expected chooser Intent to be started for result", started)
        assertEquals(RecoveryExportShareHandler.REQUEST_CODE_SHARE_EXPORT, started.requestCode)
        assertEquals(Intent.ACTION_CHOOSER, started.intent.action)
        assertTrue(
            (started.intent.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0,
        )

        @Suppress("DEPRECATION")
        val targetIntent = started.intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
        assertNotNull(targetIntent)
        assertEquals(Intent.ACTION_SEND, targetIntent!!.action)
        assertEquals("application/zip", targetIntent.type)
        @Suppress("DEPRECATION")
        val streamUri = targetIntent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        assertNotNull(streamUri)
        assertEquals(
            "${activity.applicationContext.packageName}.recovery_export_provider",
            streamUri!!.authority,
        )

        // Complete Activity result -> truthful "shared" outcome
        assertTrue(
            handler.onActivityResult(
                RecoveryExportShareHandler.REQUEST_CODE_SHARE_EXPORT,
                Activity.RESULT_OK,
            ),
        )
        assertTrue(shareResult.successCalled)
        @Suppress("UNCHECKED_CAST")
        val payload = shareResult.successValue as Map<String, Any>
        assertEquals("shared", payload["status"])
        assertEquals(1, handler.trackedGrantCount())
    }

    @Test
    fun genuineDetachRevokesTrackedUriGrantsClearsActivityAndUnregistersChannel() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = RecordingBinaryMessenger()
        val revokedUris = mutableListOf<Uri>()

        val handler = createHandler(
            activity = activity,
            uriRevoker = { uri -> revokedUris.add(uri) },
        )
        handler.attach(messenger)

        val exportFile = createReadyExportFile(activity, "learnward-recovery-detach.zip")
        val pendingShareResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "LearnWard Export",
                ),
            ),
            pendingShareResult,
        )
        assertEquals(1, handler.trackedGrantCount())

        // Genuine lifecycle detach (cleanUpFlutterEngine / onDestroy)
        handler.detach()

        assertFalse(handler.hasActiveChannel())
        assertFalse(handler.hasAttachedActivity())
        assertNull(messenger.registeredHandlers[RecoveryExportShareHandler.CHANNEL_NAME])
        assertEquals(1, revokedUris.size)
        assertEquals(0, handler.trackedGrantCount())

        // Pending share callback resolved truthfully as blocked_scope_invalidated
        assertTrue(pendingShareResult.successCalled)
        @Suppress("UNCHECKED_CAST")
        val pendingPayload = pendingShareResult.successValue as Map<String, Any>
        assertEquals("blocked_scope_invalidated", pendingPayload["status"])
        assertEquals(true, pendingPayload["revocationOk"])

        // Subsequent share call fails closed with ACTIVITY_UNAVAILABLE
        val afterDetachResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "LearnWard Export",
                ),
            ),
            afterDetachResult,
        )
        assertEquals("ACTIVITY_UNAVAILABLE", afterDetachResult.errorCode)
    }

    @Test
    fun engineReplacementReattachesChannelWithoutLosingLiveActivity() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger1 = RecordingBinaryMessenger()
        val messenger2 = RecordingBinaryMessenger()
        val revokedUris = mutableListOf<Uri>()

        val handler = createHandler(
            activity = activity,
            uriRevoker = { uri -> revokedUris.add(uri) },
        )
        handler.attach(messenger1)

        val exportFile1 = createReadyExportFile(activity, "learnward-recovery-eng1.zip")
        val firstShare = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile1.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Engine 1",
                ),
            ),
            firstShare,
        )
        assertEquals(1, handler.trackedGrantCount())

        // Replace FlutterEngine messenger on the SAME live Activity
        handler.attach(messenger2)

        // Old messenger unregistered & prior-engine grant revoked; new messenger active; live Activity preserved!
        assertNull(messenger1.registeredHandlers[RecoveryExportShareHandler.CHANNEL_NAME])
        assertNotNull(messenger2.registeredHandlers[RecoveryExportShareHandler.CHANNEL_NAME])
        assertTrue(handler.hasActiveChannel())
        assertTrue(handler.hasAttachedActivity())
        assertEquals(1, revokedUris.size)
        assertTrue(firstShare.successCalled)

        // New share on replaced engine succeeds without ACTIVITY_UNAVAILABLE
        val exportFile2 = createReadyExportFile(activity, "learnward-recovery-eng2.json")
        val secondShare = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile2.absolutePath,
                    "mimeType" to "application/json",
                    "subject" to "Engine 2",
                ),
            ),
            secondShare,
        )
        assertNull(secondShare.errorCode)
        assertNotNull(Shadows.shadowOf(activity).nextStartedActivityForResult)
    }

    @Test
    fun reattachmentRejectsDestroyedActivityAndBindsFreshRecreatedActivity() {
        val controller1 = Robolectric.buildActivity(Activity::class.java).setup()
        val oldActivity = controller1.get()
        val messenger1 = RecordingBinaryMessenger()
        val messenger2 = RecordingBinaryMessenger()

        val handler = createHandler(
            activity = oldActivity,
            uriRevoker = {},
        )
        handler.attach(messenger1)
        assertTrue(handler.hasAttachedActivity())

        // Simulate Activity destruction WITHOUT calling detach() first
        controller1.pause().stop().destroy()
        handler.attach(messenger2)
        // Must NOT silently reuse destroyed Activity!
        assertFalse(handler.hasAttachedActivity())

        val exportFile = createReadyExportFile(oldActivity, "learnward-recovery-recreate.zip")
        val rejectedResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Destroyed Activity Test",
                ),
            ),
            rejectedResult,
        )
        assertEquals("ACTIVITY_UNAVAILABLE", rejectedResult.errorCode)

        // Now reattach with a fresh recreated Activity -> works cleanly!
        val freshActivity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger3 = RecordingBinaryMessenger()
        handler.attach(messenger3, freshActivity)
        assertTrue(handler.hasAttachedActivity())

        val freshResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Fresh Activity Test",
                ),
            ),
            freshResult,
        )
        assertNull(freshResult.errorCode)
        assertNotNull(Shadows.shadowOf(freshActivity).nextStartedActivityForResult)
    }

    @Test
    fun overlappingSharesRejectedWithShareInProgress() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = RecordingBinaryMessenger()
        val handler = createHandler(
            activity = activity,
            uriRevoker = {},
        )
        handler.attach(messenger)

        val exportFile = createReadyExportFile(activity, "learnward-recovery-overlap.zip")
        val first = RecordingResult()
        val second = RecordingResult()

        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "First Share",
                ),
            ),
            first,
        )
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to exportFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Second Overlapping Share",
                ),
            ),
            second,
        )

        assertNull(first.errorCode)
        assertEquals("SHARE_IN_PROGRESS", second.errorCode)
    }

    @Test
    fun r4801PartialFailureRetainsFailedUriRetriesSuccessfullyAndNeverFalselyClaimsRevoked() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = RecordingBinaryMessenger()
        var failFirstUri = true
        val attemptedUris = mutableListOf<Uri>()

        val handler = createHandler(
            activity = activity,
            uriRevoker = { uri ->
                attemptedUris.add(uri)
                if (failFirstUri && uri.toString().contains("first-bundle.zip")) {
                    throw SecurityException("Simulated revokeUriPermission failure")
                }
            },
        )
        handler.attach(messenger)

        // Share 1 launches and returns RESULT_OK -> URI 1 remains tracked
        val file1 = createReadyExportFile(activity, "first-bundle.zip")
        val share1 = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to file1.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Bundle 1",
                ),
            ),
            share1,
        )
        handler.onActivityResult(
            RecoveryExportShareHandler.REQUEST_CODE_SHARE_EXPORT,
            Activity.RESULT_OK,
        )
        assertTrue(share1.successCalled)

        // Share 2 launches and remains active when revokeActiveGrantsAndPurge is invoked
        val file2 = createReadyExportFile(activity, "second-bundle.json")
        val share2 = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to file2.absolutePath,
                    "mimeType" to "application/json",
                    "subject" to "Bundle 2",
                ),
            ),
            share2,
        )
        assertEquals(2, handler.trackedGrantCount())

        // First revoke: URI 1 fails, URI 2 succeeds -> ok == false, 1 remaining
        val revoke1 = RecordingResult()
        handler.onMethodCall(MethodCall("revokeActiveGrantsAndPurge", null), revoke1)
        assertTrue(revoke1.successCalled)
        @Suppress("UNCHECKED_CAST")
        val revoke1Map = revoke1.successValue as Map<String, Any>
        assertEquals(false, revoke1Map["ok"])
        assertEquals(2, revoke1Map["attemptedCount"])
        assertEquals(1, revoke1Map["revokedCount"])
        assertEquals(1, revoke1Map["failedCount"])
        assertEquals(1, revoke1Map["remainingTrackedCount"])
        assertEquals(1, handler.trackedGrantCount())

        // Pending Share 2 callback must NOT falsely claim grants were revoked!
        assertTrue(share2.successCalled)
        @Suppress("UNCHECKED_CAST")
        val share2Payload = share2.successValue as Map<String, Any>
        assertEquals("blocked_scope_invalidated", share2Payload["status"])
        assertEquals(false, share2Payload["revocationOk"])
        assertFalse((share2Payload["reason"] as String).contains("grants revoked"))

        // Retry revoke: ONLY retained URI 1 is retried and succeeds!
        attemptedUris.clear()
        failFirstUri = false
        val revoke2 = RecordingResult()
        handler.onMethodCall(MethodCall("revokeActiveGrantsAndPurge", null), revoke2)
        assertTrue(revoke2.successCalled)
        @Suppress("UNCHECKED_CAST")
        val revoke2Map = revoke2.successValue as Map<String, Any>
        assertEquals(true, revoke2Map["ok"])
        assertEquals(1, revoke2Map["attemptedCount"])
        assertEquals(1, revoke2Map["revokedCount"])
        assertEquals(0, revoke2Map["failedCount"])
        assertEquals(0, revoke2Map["remainingTrackedCount"])
        assertEquals(1, attemptedUris.size)
        assertTrue(attemptedUris.single().toString().contains("first-bundle.zip"))
        assertEquals(0, handler.trackedGrantCount())
    }

    @Test
    fun rejectsUnconfinedPathsAndDisallowedMimeTypes() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val messenger = RecordingBinaryMessenger()
        val handler = createHandler(
            activity = activity,
            uriRevoker = {},
        )
        handler.attach(messenger)

        val outsideFile = File(activity.applicationContext.cacheDir, "outside-ready.zip")
        outsideFile.writeBytes(byteArrayOf(1, 2, 3, 4))

        val outsideResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to outsideFile.absolutePath,
                    "mimeType" to "application/zip",
                    "subject" to "Outside Test",
                ),
            ),
            outsideResult,
        )
        assertEquals("INVALID_EXPORT_PATH", outsideResult.errorCode)
        assertEquals(0, handler.trackedGrantCount())

        val readyFile = createReadyExportFile(activity, "valid-for-mime-test.zip")
        val badMimeResult = RecordingResult()
        handler.onMethodCall(
            MethodCall(
                "shareExportFile",
                mapOf(
                    "filePath" to readyFile.absolutePath,
                    "mimeType" to "text/plain",
                    "subject" to "Bad MIME",
                ),
            ),
            badMimeResult,
        )
        assertEquals("INVALID_MIME_TYPE", badMimeResult.errorCode)
        assertEquals(0, handler.trackedGrantCount())
    }
}
