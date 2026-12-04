package com.learnward.app

/**
 * Verifiable, redacted outcome of revoking tracked Android `FileProvider` URI
 * grants (`docs/27 §5.2, §6.5`, `Q3`, `C1-I19`, `R48-01`).
 *
 * Never embeds raw URIs, filesystem paths, exception messages, or PII.
 */
data class RecoveryGrantRevocationResult(
    val ok: Boolean,
    val attemptedCount: Int,
    val revokedCount: Int,
    val failedCount: Int,
    val remainingTrackedCount: Int,
    val errorSummary: String? = null,
) {
    fun toChannelMap(): Map<String, Any> {
        val map = LinkedHashMap<String, Any>()
        map["ok"] = ok
        map["attemptedCount"] = attemptedCount
        map["revokedCount"] = revokedCount
        map["failedCount"] = failedCount
        map["remainingTrackedCount"] = remainingTrackedCount
        if (errorSummary != null) {
            map["reason"] = errorSummary
        }
        return map
    }
}

/**
 * Thread-safe, pure-JVM-testable coordinator for tracking and revoking active
 * URI grants (`R48-01`).
 *
 * Guarantees:
 * - Tracked grants are NEVER cleared prior to OS revocation.
 * - Every tracked grant in the snapshot is attempted even if an earlier grant
 *   throws during revocation.
 * - Only grants whose revocation succeeded are removed from tracking; failed
 *   grants remain tracked for subsequent retry attempts.
 * - Diagnostic summaries are strictly redacted (counts only; zero URIs/paths/PII).
 */
class RecoveryGrantRevocationCoordinator<T : Any>(
    private val revokeGrant: (T) -> Unit,
) {
    private val lock = Any()
    private val trackedGrants = LinkedHashSet<T>()

    fun track(grant: T) {
        synchronized(lock) {
            trackedGrants.add(grant)
        }
    }

    fun trackedCount(): Int {
        synchronized(lock) {
            return trackedGrants.size
        }
    }

    fun isTracked(grant: T): Boolean {
        synchronized(lock) {
            return trackedGrants.contains(grant)
        }
    }

    /**
     * Attempts to revoke a single tracked [grant].
     *
     * Removes [grant] from tracking ONLY if [revokeGrant] succeeds; otherwise
     * retains it in [trackedGrants] so a subsequent [revokeAllTracked] retries it.
     */
    fun revokeSingle(grant: T): Boolean {
        return try {
            revokeGrant(grant)
            synchronized(lock) {
                trackedGrants.remove(grant)
            }
            true
        } catch (_: Exception) {
            // Retain failed grant for subsequent revocation retries.
            false
        }
    }

    /**
     * Attempts to revoke every currently tracked grant without clearing tracking
     * ahead of OS execution.
     *
     * Idempotent when zero grants are tracked (`ok == true`, counts == 0).
     */
    fun revokeAllTracked(): RecoveryGrantRevocationResult {
        val snapshot: List<T> = synchronized(lock) {
            trackedGrants.toList()
        }
        if (snapshot.isEmpty()) {
            return RecoveryGrantRevocationResult(
                ok = true,
                attemptedCount = 0,
                revokedCount = 0,
                failedCount = 0,
                remainingTrackedCount = 0,
                errorSummary = null,
            )
        }

        val succeeded = ArrayList<T>(snapshot.size)
        var failedCount = 0

        for (grant in snapshot) {
            try {
                revokeGrant(grant)
                succeeded.add(grant)
            } catch (_: Exception) {
                failedCount++
            }
        }

        val remainingCount = synchronized(lock) {
            for (grant in succeeded) {
                trackedGrants.remove(grant)
            }
            trackedGrants.size
        }

        val revokedCount = succeeded.size
        val ok = failedCount == 0
        val summary = if (ok) {
            null
        } else {
            "Failed to revoke $failedCount of ${snapshot.size} active URI grant(s)."
        }

        return RecoveryGrantRevocationResult(
            ok = ok,
            attemptedCount = snapshot.size,
            revokedCount = revokedCount,
            failedCount = failedCount,
            remainingTrackedCount = remainingCount,
            errorSummary = summary,
        )
    }

    companion object {
        /**
         * Builds a truthful, redacted `shareExportFile` completion payload when
         * scope invalidation interrupts an active share session (`R48-01`).
         *
         * Never claims URI grants were revoked when [outcome.ok] is `false`.
         */
        fun buildScopeInvalidatedSharePayload(
            outcome: RecoveryGrantRevocationResult,
        ): Map<String, Any> {
            val reason = if (outcome.ok) {
                "Scope invalidated; active FileProvider URI grants revoked."
            } else {
                "Scope invalidated; active FileProvider URI grant revocation incomplete " +
                    "(${outcome.failedCount} of ${outcome.attemptedCount} failed)."
            }
            return mapOf(
                "status" to "blocked_scope_invalidated",
                "revocationOk" to outcome.ok,
                "reason" to reason,
            )
        }
    }
}
