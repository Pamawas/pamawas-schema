-- Partial indexes for the polling/claim queries that previously seq-scanned
-- small state tables on every tick (scheduler 30s, investigator 1s/5s/15s,
-- reporter 45s). Each query selects a narrow status subset from a table that
-- is mostly terminal rows, so a partial index keeps the working set tiny
-- regardless of how much history accumulates.
--
-- CONCURRENTLY is intentionally not used: the migration runner wraps each
-- file in a transaction, and these tables are small (hundreds of rows).

-- Investigator claim_next_queued_run: status='queued' AND run_kind='investigation'
-- ORDER BY started_at, id FOR UPDATE SKIP LOCKED.
CREATE INDEX idx_investigation_runs_queued_claim
    ON investigation_runs (started_at, id)
    WHERE status = 'queued' AND run_kind = 'investigation';

-- Investigator list_due_investigation_retries: status='failed_retryable'
-- AND (next_retry_at IS NULL OR next_retry_at <= now()).
CREATE INDEX idx_investigation_runs_retry_due
    ON investigation_runs (next_retry_at, id)
    WHERE status = 'failed_retryable';

-- Investigator requeue_stale_running: status='running' AND updated_at < cutoff.
CREATE INDEX idx_investigation_runs_stale_running
    ON investigation_runs (updated_at)
    WHERE status = 'running';

-- Investigator claim_next_stale_verification: status='queued' AND
-- next_verify_at <= now() ORDER BY next_verify_at, incident_id.
CREATE INDEX idx_stale_verifications_queued_due
    ON stale_verifications (next_verify_at, incident_id)
    WHERE status = 'queued';

-- Scheduler requeueStaleReportRequests and dispatchPendingDailyRequests:
-- pending requests with no report, ordered by created_at.
CREATE INDEX idx_report_requests_pending_due
    ON report_requests (created_at, id)
    WHERE status = 'pending';

-- Scheduler requeueStaleReportRequests: generating requests with expired lease.
CREATE INDEX idx_report_requests_generating_lease
    ON report_requests (lease_expires_at)
    WHERE status = 'generating';

-- Scheduler checkHighSeverityFollowUp: pending high_severity requests with an
-- incident_id, and the NOT EXISTS report check.
CREATE INDEX idx_report_requests_high_severity_pending
    ON report_requests (incident_id)
    WHERE request_type = 'high_severity' AND status = 'pending';

-- Scheduler checkAndEnqueueStaleIncidentVerifications: open/investigating
-- incidents ordered by last_event_at.
CREATE INDEX idx_incidents_stale_open
    ON incidents (last_event_at, id)
    WHERE status IN ('open', 'investigating');

-- Correlator fetchAndLeaseOutboxItems: pending, due retryable, or expired lease
-- ORDER BY created_at, id FOR UPDATE SKIP LOCKED.
CREATE INDEX idx_investigation_outbox_claim
    ON investigation_outbox (created_at, id)
    WHERE status IN ('pending', 'retryable', 'leased');

-- Reporter RetryDueDeliveries / RecoverStalledDeliveries: due pending or
-- retryable attempts, and expired sending leases.
CREATE INDEX idx_delivery_attempts_due
    ON delivery_attempts (next_attempt_at)
    WHERE status IN ('pending', 'retryable');

CREATE INDEX idx_delivery_attempts_sending_lease
    ON delivery_attempts (lease_expires_at)
    WHERE status = 'sending';
