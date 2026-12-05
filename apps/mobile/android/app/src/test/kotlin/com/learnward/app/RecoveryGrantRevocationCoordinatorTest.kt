package com.learnward.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Deterministic JVM unit tests for [RecoveryGrantRevocationCoordinator] and
 * [RecoveryGrantRevocationResult] (`R48-01`, `Q3`, `C1-I19`).
 */
class RecoveryGrantRevocationCoordinatorTest {

    @Test
    fun allUriRevocationsSucceed() {
        val revoked = mutableListOf<String>()
        val coordinator = RecoveryGrantRevocationCoordinator<String> { uri ->
            revoked.add(uri)
        }
        coordinator.track("content://com.learnward.app.recovery_export_provider/recovery_exports/a.zip")
        coordinator.track("content://com.learnward.app.recovery_export_provider/recovery_exports/b.json")

        val result = coordinator.revokeAllTracked()

        assertTrue(result.ok)
        assertEquals(2, result.attemptedCount)
        assertEquals(2, result.revokedCount)
        assertEquals(0, result.failedCount)
        assertEquals(0, result.remainingTrackedCount)
        assertNull(result.errorSummary)
        assertEquals(0, coordinator.trackedCount())
        assertEquals(2, revoked.size)

        val channelMap = result.toChannelMap()
        assertEquals(true, channelMap["ok"])
        assertEquals(2, channelMap["attemptedCount"])
        assertEquals(2, channelMap["revokedCount"])
        assertEquals(0, channelMap["failedCount"])
        assertEquals(0, channelMap["remainingTrackedCount"])
        assertFalse(channelMap.containsKey("reason"))
    }

    @Test
    fun firstUriFailsAndSecondUriStillAttemptedAndSucceeds() {
        val attempted = mutableListOf<String>()
        val uri1 = "content://com.learnward.app.recovery_export_provider/recovery_exports/fail1.zip"
        val uri2 = "content://com.learnward.app.recovery_export_provider/recovery_exports/ok2.zip"

        val coordinator = RecoveryGrantRevocationCoordinator<String> { uri ->
            attempted.add(uri)
            if (uri == uri1) {
                throw SecurityException("Simulated OS revoke failure for $uri1")
            }
        }
        coordinator.track(uri1)
        coordinator.track(uri2)

        val result = coordinator.revokeAllTracked()

        assertFalse(result.ok)
        assertEquals(2, result.attemptedCount)
        assertEquals(1, result.revokedCount)
        assertEquals(1, result.failedCount)
        assertEquals(1, result.remainingTrackedCount)
        assertEquals(listOf(uri1, uri2), attempted)
        assertTrue(coordinator.isTracked(uri1))
        assertFalse(coordinator.isTracked(uri2))
        assertEquals(1, coordinator.trackedCount())

        val channelMap = result.toChannelMap()
        assertEquals(false, channelMap["ok"])
        assertEquals(2, channelMap["attemptedCount"])
        assertEquals(1, channelMap["revokedCount"])
        assertEquals(1, channelMap["failedCount"])
        assertEquals(1, channelMap["remainingTrackedCount"])
    }

    @Test
    fun allUriRevocationsFailRetainsAllGrants() {
        val uri1 = "content://com.learnward.app.recovery_export_provider/recovery_exports/f1.zip"
        val uri2 = "content://com.learnward.app.recovery_export_provider/recovery_exports/f2.zip"

        val coordinator = RecoveryGrantRevocationCoordinator<String> {
            throw RuntimeException("OS binder failure")
        }
        coordinator.track(uri1)
        coordinator.track(uri2)

        val result = coordinator.revokeAllTracked()

        assertFalse(result.ok)
        assertEquals(2, result.attemptedCount)
        assertEquals(0, result.revokedCount)
        assertEquals(2, result.failedCount)
        assertEquals(2, result.remainingTrackedCount)
        assertTrue(coordinator.isTracked(uri1))
        assertTrue(coordinator.isTracked(uri2))
        assertEquals(2, coordinator.trackedCount())
    }

    @Test
    fun failedUriIsRetainedAndSuccessfullyRetriedOnSubsequentRevoke() {
        val uri1 = "content://com.learnward.app.recovery_export_provider/recovery_exports/transient.zip"
        val uri2 = "content://com.learnward.app.recovery_export_provider/recovery_exports/steady.zip"
        var failFirstAttempt = true
        val attempts = mutableListOf<String>()

        val coordinator = RecoveryGrantRevocationCoordinator<String> { uri ->
            attempts.add(uri)
            if (uri == uri1 && failFirstAttempt) {
                throw SecurityException("Transient OS failure")
            }
        }
        coordinator.track(uri1)
        coordinator.track(uri2)

        val first = coordinator.revokeAllTracked()
        assertFalse(first.ok)
        assertEquals(1, first.failedCount)
        assertEquals(1, first.remainingTrackedCount)
        assertTrue(coordinator.isTracked(uri1))
        assertFalse(coordinator.isTracked(uri2))

        // Retry after transient failure resolves: ONLY uri1 is retried and succeeds!
        attempts.clear()
        failFirstAttempt = false
        val second = coordinator.revokeAllTracked()
        assertTrue(second.ok)
        assertEquals(1, second.attemptedCount)
        assertEquals(1, second.revokedCount)
        assertEquals(0, second.failedCount)
        assertEquals(0, second.remainingTrackedCount)
        assertEquals(listOf(uri1), attempts)
        assertEquals(0, coordinator.trackedCount())
    }

    @Test
    fun singleUriRevocationRetainsGrantOnFailureForRetry() {
        val uri = "content://com.learnward.app.recovery_export_provider/recovery_exports/launch_fail.zip"
        var shouldFail = true
        val coordinator = RecoveryGrantRevocationCoordinator<String> {
            if (shouldFail) throw SecurityException("Transient revokeSingle failure")
        }
        coordinator.track(uri)

        assertFalse(coordinator.revokeSingle(uri))
        assertTrue(coordinator.isTracked(uri))

        shouldFail = false
        val retry = coordinator.revokeAllTracked()
        assertTrue(retry.ok)
        assertEquals(1, retry.revokedCount)
        assertEquals(0, coordinator.trackedCount())
    }

    @Test
    fun repeatedRevokeCallsAreIdempotent() {
        var revokerCalls = 0
        val coordinator = RecoveryGrantRevocationCoordinator<String> {
            revokerCalls++
        }

        val emptyFirst = coordinator.revokeAllTracked()
        assertTrue(emptyFirst.ok)
        assertEquals(0, emptyFirst.attemptedCount)
        assertEquals(0, emptyFirst.revokedCount)
        assertEquals(0, emptyFirst.failedCount)
        assertEquals(0, emptyFirst.remainingTrackedCount)
        assertEquals(0, revokerCalls)

        coordinator.track("content://com.learnward.app.recovery_export_provider/recovery_exports/one.zip")
        val afterTrack = coordinator.revokeAllTracked()
        assertTrue(afterTrack.ok)
        assertEquals(1, afterTrack.revokedCount)
        assertEquals(1, revokerCalls)

        // Calling again with no remaining tracked URIs is a clean idempotent no-op
        val repeated = coordinator.revokeAllTracked()
        assertTrue(repeated.ok)
        assertEquals(0, repeated.attemptedCount)
        assertEquals(0, repeated.revokedCount)
        assertEquals(0, repeated.failedCount)
        assertEquals(0, repeated.remainingTrackedCount)
        assertEquals(1, revokerCalls)
    }

    @Test
    fun shareResultCallbacksDoNotFalselyClaimSuccessfulRevocationWhenFailed() {
        val failedOutcome = RecoveryGrantRevocationResult(
            ok = false,
            attemptedCount = 2,
            revokedCount = 1,
            failedCount = 1,
            remainingTrackedCount = 1,
            errorSummary = "Failed to revoke 1 of 2 active URI grant(s).",
        )
        val failedPayload = RecoveryGrantRevocationCoordinator.buildScopeInvalidatedSharePayload(
            failedOutcome,
        )
        assertEquals("blocked_scope_invalidated", failedPayload["status"])
        assertEquals(false, failedPayload["revocationOk"])
        val failedReason = failedPayload["reason"] as String
        assertFalse(failedReason.contains("grants revoked"))
        assertTrue(failedReason.contains("incomplete"))
        assertTrue(failedReason.contains("1 of 2 failed"))

        val okOutcome = RecoveryGrantRevocationResult(
            ok = true,
            attemptedCount = 1,
            revokedCount = 1,
            failedCount = 0,
            remainingTrackedCount = 0,
        )
        val okPayload = RecoveryGrantRevocationCoordinator.buildScopeInvalidatedSharePayload(
            okOutcome,
        )
        assertEquals("blocked_scope_invalidated", okPayload["status"])
        assertEquals(true, okPayload["revocationOk"])
        assertTrue((okPayload["reason"] as String).contains("revoked"))
    }

    @Test
    fun noPiiOrRawPathsExposedInDiagnosticResults() {
        val sensitiveUri =
            "content://com.learnward.app.recovery_export_provider/recovery_exports/child-aria-smith-secret.zip"
        val sensitivePath = "/data/user/0/com.learnward.app/cache/exports/ready/child-aria-smith-secret.zip"
        val sensitiveToken = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.secret-jwt"

        val coordinator = RecoveryGrantRevocationCoordinator<String> {
            throw SecurityException(
                "Permission denial for $sensitivePath uri=$sensitiveUri bearer=$sensitiveToken",
            )
        }
        coordinator.track(sensitiveUri)

        val result = coordinator.revokeAllTracked()
        val serializedChannel = result.toChannelMap().toString()
        val serializedSharePayload =
            RecoveryGrantRevocationCoordinator.buildScopeInvalidatedSharePayload(result).toString()

        for (diagnostic in listOf(serializedChannel, serializedSharePayload)) {
            assertFalse(diagnostic.contains("aria-smith"))
            assertFalse(diagnostic.contains("/data/user/0"))
            assertFalse(diagnostic.contains("content://"))
            assertFalse(diagnostic.contains("eyJhbGci"))
            assertFalse(diagnostic.contains("secret-jwt"))
            assertFalse(diagnostic.contains("Permission denial"))
        }
    }
}
