-- Pamawas PostgreSQL baseline for an empty database.

-- Event ingestion and deduplication

CREATE TABLE events (
    id               TEXT        PRIMARY KEY,
    source           TEXT        NOT NULL,
    source_event_id  TEXT,
    fingerprint      TEXT,
    type             TEXT        NOT NULL,
    occurred_at      TIMESTAMPTZ NOT NULL,
    received_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    service          TEXT,
    environment      TEXT        NOT NULL,
    severity         TEXT        NOT NULL
        CHECK (severity IN ('debug', 'info', 'warning', 'high', 'critical')),
    title            TEXT        NOT NULL,
    status           TEXT        NOT NULL
        CHECK (status IN ('firing', 'resolved', 'informational')),
    labels           JSONB       NOT NULL DEFAULT '{}'::jsonb,
    raw_payload      JSONB,
    schema_version   INTEGER     NOT NULL DEFAULT 1 CHECK (schema_version > 0),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    condition_ref    JSONB,
    UNIQUE (source, source_event_id),
    CONSTRAINT events_condition_ref_object_check
        CHECK (condition_ref IS NULL OR jsonb_typeof(condition_ref) = 'object')
);

CREATE UNIQUE INDEX events_source_fingerprint_occurred_at_key
    ON events (source, fingerprint, occurred_at)
    WHERE source_event_id IS NULL AND fingerprint IS NOT NULL;

CREATE INDEX events_occurred_at_idx    ON events (occurred_at);
CREATE INDEX events_service_time_idx   ON events (environment, service, occurred_at);
CREATE INDEX events_status_time_idx    ON events (status, occurred_at);

-- Incident correlation

CREATE TABLE incidents (
    id                   TEXT        PRIMARY KEY,
    title                TEXT        NOT NULL,
    status               TEXT        NOT NULL
        CHECK (status IN ('open', 'investigating', 'resolved', 'suppressed')),
    started_at           TIMESTAMPTZ NOT NULL,
    last_event_at        TIMESTAMPTZ NOT NULL,
    resolved_at          TIMESTAMPTZ,
    severity             TEXT        NOT NULL
        CHECK (severity IN ('debug', 'info', 'warning', 'high', 'critical')),
    environment          TEXT        NOT NULL,
    affected_services    TEXT[]      NOT NULL DEFAULT '{}',
    correlation_policy   TEXT        NOT NULL,
    correlation_version  INTEGER     NOT NULL CHECK (correlation_version > 0),
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    identity_key         TEXT        NOT NULL,
    CHECK ((status = 'resolved') = (resolved_at IS NOT NULL)),
    CHECK (last_event_at >= started_at)
);

CREATE UNIQUE INDEX incidents_open_identity_key_idx
    ON incidents (environment, identity_key)
    WHERE status IN ('open', 'investigating');

CREATE INDEX incidents_env_title_started_idx
    ON incidents (environment, title, started_at DESC);

CREATE INDEX incidents_affected_services_gin
    ON incidents USING GIN (affected_services);

CREATE TABLE incident_events (
    incident_id        TEXT    NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    event_id           TEXT    NOT NULL REFERENCES events(id)    ON DELETE RESTRICT,
    correlation_reason TEXT    NOT NULL,
    policy_version     INTEGER NOT NULL CHECK (policy_version > 0),
    attached_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (incident_id, event_id),
    UNIQUE (event_id, policy_version)
);

CREATE TABLE correlation_decisions (
    event_id       TEXT        NOT NULL REFERENCES events(id) ON DELETE CASCADE,
    policy_version INTEGER     NOT NULL CHECK (policy_version > 0),
    decision       TEXT        NOT NULL
        CHECK (decision IN ('new_incident', 'extended_incident', 'resolved_incident', 'ignored')),
    incident_id    TEXT        REFERENCES incidents(id) ON DELETE CASCADE,
    decided_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (event_id, policy_version),
    -- A decision that produced an incident must name it; an ignored event must not.
    CONSTRAINT correlation_decisions_incident_required
        CHECK ((decision = 'ignored') = (incident_id IS NULL))
);

CREATE INDEX correlation_decisions_decided_at_idx
    ON correlation_decisions (decided_at);

CREATE INDEX idx_correlation_decisions_incident_id
    ON correlation_decisions (incident_id);

-- Telemetry catalogs and recommendation policies

CREATE TABLE telemetry_catalog_entries (
    provider       TEXT        NOT NULL CHECK (provider IN ('prometheus', 'loki')),
    resource_kind  TEXT        NOT NULL CHECK (resource_kind IN ('metric', 'label')),
    resource_name  TEXT        NOT NULL,
    search_text    TEXT        NOT NULL DEFAULT '',
    metadata       JSONB       NOT NULL DEFAULT '{}'::jsonb,
    first_seen_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_seen_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (provider, resource_kind, resource_name)
);

CREATE INDEX telemetry_catalog_entries_last_seen_idx
    ON telemetry_catalog_entries (provider, last_seen_at DESC);

CREATE TABLE telemetry_catalog_revisions (
    id            TEXT        PRIMARY KEY,
    content_hash  TEXT        NOT NULL UNIQUE,
    catalog       JSONB       NOT NULL,
    entry_count   INTEGER     NOT NULL CHECK (entry_count >= 0),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (jsonb_typeof(catalog) = 'object')
);

CREATE TABLE telemetry_catalog_sync_state (
    provider            TEXT PRIMARY KEY CHECK (provider IN ('prometheus', 'loki')),
    last_attempted_at   TIMESTAMPTZ,
    last_succeeded_at   TIMESTAMPTZ,
    last_error_class    TEXT,
    entry_count         INTEGER NOT NULL DEFAULT 0 CHECK (entry_count >= 0),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    failure_count       INTEGER     NOT NULL DEFAULT 0 CHECK (failure_count >= 0),
    next_retry_at       TIMESTAMPTZ,
    lease_token         UUID,
    lease_expires_at    TIMESTAMPTZ,
    catalog_revision_id TEXT        REFERENCES telemetry_catalog_revisions(id)
);

CREATE TABLE investigation_policies (
    id                    TEXT        NOT NULL CHECK (char_length(id) BETWEEN 1 AND 128),
    version               INTEGER     NOT NULL CHECK (version > 0),
    enabled               BOOLEAN     NOT NULL DEFAULT false,
    priority              INTEGER     NOT NULL DEFAULT 0,
    labels                JSONB       NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(labels) = 'object'),
    provider              TEXT        NOT NULL CHECK (provider IN ('prometheus', 'loki')),
    metric_type           TEXT,
    metric_unit           TEXT,
    minimum_observations  INTEGER     NOT NULL DEFAULT 1 CHECK (minimum_observations > 0),
    recommendation        TEXT        NOT NULL CHECK (char_length(btrim(recommendation)) BETWEEN 1 AND 1500),
    runbook_reference     TEXT        CHECK (char_length(btrim(runbook_reference)) BETWEEN 1 AND 500),
    approved_by           TEXT        NOT NULL CHECK (char_length(btrim(approved_by)) > 0),
    approved_at           TIMESTAMPTZ NOT NULL,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (id, version),
    CHECK (provider = 'prometheus' OR (metric_type IS NULL AND metric_unit IS NULL))
);

-- Investigations, checkpoints, and stale incident verification

CREATE TABLE investigation_runs (
    id               TEXT        PRIMARY KEY,
    incident_id      TEXT        NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    request_key_hash TEXT        NOT NULL,
    status           TEXT        NOT NULL
        CHECK (status IN (
            'queued', 'running', 'completed', 'unknown',
            'failed_retryable', 'failed_terminal'
        )),
    model_provider   TEXT        NOT NULL,
    model_name       TEXT        NOT NULL,
    prompt_version   TEXT        NOT NULL,
    tool_contract    INTEGER     NOT NULL CHECK (tool_contract > 0),
    max_tool_calls   INTEGER     NOT NULL CHECK (max_tool_calls >= 0),
    attempts         INTEGER     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    max_attempts     INTEGER     NOT NULL DEFAULT 5 CHECK (max_attempts >= 1),
    next_retry_at    TIMESTAMPTZ,
    started_at       TIMESTAMPTZ,
    completed_at     TIMESTAMPTZ,
    safe_error_code  TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    run_kind         TEXT        NOT NULL DEFAULT 'investigation'
        CONSTRAINT investigation_runs_run_kind_check CHECK (run_kind IN ('investigation', 'verification')),
    catalog_revision_id TEXT     REFERENCES telemetry_catalog_revisions(id) ON DELETE RESTRICT,
    recommendation_policy_id TEXT,
    recommendation_policy_version INTEGER,
    prompt_context_audit JSONB
        CHECK (prompt_context_audit IS NULL OR jsonb_typeof(prompt_context_audit) = 'object'),
    UNIQUE (incident_id, request_key_hash),
    CONSTRAINT investigation_runs_recommendation_policy_fkey
        FOREIGN KEY (recommendation_policy_id, recommendation_policy_version)
        REFERENCES investigation_policies (id, version) MATCH FULL,
    CHECK (attempts <= max_attempts),
    CHECK (completed_at IS NULL OR started_at IS NULL OR completed_at >= started_at)
);

CREATE INDEX idx_investigation_runs_latest_full
    ON investigation_runs (incident_id, completed_at DESC, created_at DESC)
    WHERE run_kind = 'investigation' AND status = 'completed';

CREATE INDEX investigation_runs_catalog_revision_id_idx
    ON investigation_runs (catalog_revision_id)
    WHERE catalog_revision_id IS NOT NULL;

CREATE TABLE investigation_context_snapshots (
    run_id              TEXT        PRIMARY KEY REFERENCES investigation_runs(id) ON DELETE CASCADE,
    catalog_revision_id TEXT        NOT NULL REFERENCES telemetry_catalog_revisions(id),
    context_hash        TEXT        NOT NULL CHECK (context_hash ~ '^[0-9a-f]{64}$'),
    context             JSONB       NOT NULL CHECK (
        jsonb_typeof(context) = 'object' AND octet_length(context::text) <= 262144
    ),
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE tool_executions (
    id                  TEXT    PRIMARY KEY,
    run_id              TEXT    NOT NULL REFERENCES investigation_runs(id) ON DELETE CASCADE,
    sequence_no         INTEGER NOT NULL CHECK (sequence_no >= 0),
    tool_name           TEXT    NOT NULL,
    arguments_redacted  JSONB   NOT NULL DEFAULT '{}'::jsonb,
    result_summary      JSONB   NOT NULL DEFAULT '{}'::jsonb,
    result_hash         TEXT,
    status              TEXT    NOT NULL,
    duration_ms         INTEGER NOT NULL CHECK (duration_ms >= 0),
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (run_id, sequence_no)
);

CREATE TABLE evidence (
    id                   TEXT             PRIMARY KEY,
    incident_id          TEXT             NOT NULL REFERENCES incidents(id)         ON DELETE CASCADE,
    run_id               TEXT             NOT NULL REFERENCES investigation_runs(id) ON DELETE CASCADE,
    type                 TEXT             NOT NULL
        CONSTRAINT evidence_type_check
        CHECK (type IN ('fact', 'likely_cause', 'hypothesis', 'unknown', 'recommendation')),
    content              TEXT             NOT NULL,
    source               TEXT             NOT NULL
        CONSTRAINT evidence_source_check
        CHECK (source IN ('prometheus', 'loki', 'alert', 'incidents', 'llm', 'system')),
    confidence           DOUBLE PRECISION NOT NULL CHECK (confidence >= 0.0 AND confidence <= 1.0),
    supports_evidence    TEXT[]           NOT NULL DEFAULT '{}',
    contradicts_evidence TEXT[]           NOT NULL DEFAULT '{}',
    ordinal              INTEGER          NOT NULL CHECK (ordinal >= 0),
    -- Extended data columns (metrics / logs from Prometheus & Loki)
    metrics              JSONB            DEFAULT '[]'::jsonb,
    logs                 JSONB            DEFAULT '[]'::jsonb,
    version              INTEGER          NOT NULL DEFAULT 0,
    created_at           TIMESTAMPTZ      NOT NULL DEFAULT now(),
    updated_at           TIMESTAMPTZ      DEFAULT now(),
    source_detail        TEXT             NOT NULL DEFAULT '',
    UNIQUE (run_id, ordinal)
);

CREATE INDEX idx_evidence_incident_id ON evidence (incident_id);
CREATE INDEX idx_evidence_version     ON evidence (id, version);

CREATE TABLE stale_verifications (
    incident_id      TEXT        PRIMARY KEY REFERENCES incidents(id) ON DELETE CASCADE,
    status           TEXT        NOT NULL
        CHECK (status IN ('queued', 'running', 'completed', 'failed')),
    verdict          TEXT
        CHECK (verdict IS NULL OR verdict IN ('recovered', 'still_down', 'inconclusive')),
    reason           TEXT,
    run_id           TEXT        REFERENCES investigation_runs(id) ON DELETE SET NULL,
    attempts         INTEGER     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    max_attempts     INTEGER     NOT NULL DEFAULT 3 CHECK (max_attempts >= 1),
    lease_expires_at TIMESTAMPTZ,
    verified_at      TIMESTAMPTZ,
    next_verify_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    reported_at      TIMESTAMPTZ,
    safe_error_code  TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_stale_verifications_status_next
    ON stale_verifications (status, next_verify_at);

CREATE INDEX idx_stale_verifications_unreported
    ON stale_verifications (status, reported_at)
    WHERE status = 'completed' AND reported_at IS NULL;

CREATE INDEX idx_stale_verifications_run_id
    ON stale_verifications (run_id);

-- Investigation outbox and dead letters

CREATE TABLE investigation_outbox (
    id               TEXT        PRIMARY KEY,
    incident_id      TEXT        NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    contract_version INTEGER     NOT NULL CHECK (contract_version > 0),
    request_key_hash TEXT        NOT NULL UNIQUE,
    -- reason distinguishes creation vs resolution notifications;
    -- 'incident_resolved' triggers an immediate solved-alert message.
    reason           TEXT        NOT NULL DEFAULT 'incident_created'
        CHECK (reason IN ('incident_created', 'incident_resolved')),
    status           TEXT        NOT NULL
        CHECK (status IN ('pending', 'leased', 'delivered', 'retryable', 'failed_terminal')),
    attempts         INTEGER     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    lease_expires_at TIMESTAMPTZ,
    next_attempt_at  TIMESTAMPTZ,
    safe_error_code  TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX investigation_outbox_reason_idx
    ON investigation_outbox (reason, status);

CREATE INDEX idx_investigation_outbox_incident_id
    ON investigation_outbox (incident_id);

-- Dead letters retain their incident ID after the incident is deleted.
CREATE TABLE investigation_outbox_dead_letter (
    id               TEXT        PRIMARY KEY, -- outbox row id
    incident_id      TEXT        NOT NULL,
    contract_version INTEGER     NOT NULL CHECK (contract_version > 0),
    request_key_hash TEXT        NOT NULL,
    reason           TEXT        NOT NULL,
    attempts         INTEGER     NOT NULL CHECK (attempts >= 0),
    safe_error_code  TEXT,
    dead_lettered_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX investigation_outbox_dead_letter_time_idx
    ON investigation_outbox_dead_letter (dead_lettered_at);

-- Report requests, snapshots, and delivery

CREATE TABLE report_requests (
    id               TEXT        PRIMARY KEY,
    request_type     TEXT        NOT NULL CHECK (request_type IN ('daily', 'high_severity')),
    period_start     TIMESTAMPTZ NOT NULL,
    period_end       TIMESTAMPTZ NOT NULL,
    timezone         TEXT        NOT NULL,
    idempotency_hash TEXT        NOT NULL UNIQUE,
    status           TEXT        NOT NULL
        CHECK (status IN (
            'pending', 'generating', 'generated',
            'failed_retryable', 'failed_terminal'
        )),
    attempts         INTEGER     NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_attempt_at  TIMESTAMPTZ,
    lease_expires_at TIMESTAMPTZ,
    safe_error_code  TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    incident_id      TEXT        REFERENCES incidents(id) ON DELETE CASCADE,
    CHECK (period_end > period_start)
);

CREATE INDEX report_requests_incident_id_idx
    ON report_requests (incident_id)
    WHERE incident_id IS NOT NULL;

CREATE TABLE reports (
    id               TEXT        PRIMARY KEY,
    request_id       TEXT        NOT NULL UNIQUE REFERENCES report_requests(id) ON DELETE RESTRICT,
    report_type      TEXT        NOT NULL CHECK (report_type IN ('daily', 'high_severity')),
    period_start     TIMESTAMPTZ NOT NULL,
    period_end       TIMESTAMPTZ NOT NULL,
    timezone         TEXT        NOT NULL,
    template_version TEXT        NOT NULL,
    content          TEXT        NOT NULL,
    generated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    status           TEXT        NOT NULL
        CHECK (status IN (
            'generated', 'partially_delivered', 'delivered', 'delivery_failed'
        )),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    discord_payload  JSONB,
    CHECK (period_end > period_start)
);

CREATE TABLE report_incidents (
    report_id        TEXT NOT NULL REFERENCES reports(id)   ON DELETE CASCADE,
    incident_id      TEXT NOT NULL REFERENCES incidents(id) ON DELETE RESTRICT,
    inclusion_reason TEXT NOT NULL,
    run_id           TEXT REFERENCES investigation_runs(id) ON DELETE SET NULL,
    PRIMARY KEY (report_id, incident_id)
);

CREATE INDEX idx_report_incidents_run_id
    ON report_incidents (run_id);

CREATE TABLE delivery_attempts (
    id                   TEXT    PRIMARY KEY,
    report_id            TEXT    NOT NULL REFERENCES reports(id) ON DELETE CASCADE,
    channel              TEXT    NOT NULL CHECK (channel IN ('discord', 'telegram', 'email')),
    destination_key      TEXT    NOT NULL,
    status               TEXT    NOT NULL
        CHECK (status IN ('pending', 'sending', 'sent', 'retryable', 'failed_terminal')),
    attempts             INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    lease_expires_at     TIMESTAMPTZ,
    next_attempt_at      TIMESTAMPTZ,
    provider_message_id  TEXT,
    safe_error_code      TEXT,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (report_id, channel, destination_key)
);

-- Request idempotency

CREATE TABLE idempotency_records (
    audience          TEXT        NOT NULL,
    caller            TEXT        NOT NULL,
    key_hash          TEXT        NOT NULL,
    request_hash      TEXT        NOT NULL,
    status            TEXT        NOT NULL
        CHECK (status IN ('processing', 'completed', 'conflict')),
    result_reference  TEXT,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at        TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (audience, caller, key_hash)
);

CREATE INDEX idempotency_records_expires_at_idx
    ON idempotency_records (expires_at);

-- Investigation reviews and report feedback

CREATE TABLE investigation_reviews (
    id               TEXT    PRIMARY KEY,
    incident_id      TEXT    NOT NULL REFERENCES incidents(id)         ON DELETE CASCADE,
    run_id           TEXT    NOT NULL REFERENCES investigation_runs(id) ON DELETE CASCADE,
    evidence_id      TEXT    REFERENCES evidence(id)                   ON DELETE SET NULL,
    verdict          TEXT    NOT NULL
        CHECK (verdict IN ('correct', 'incorrect', 'partially_correct', 'unknown')),
    corrected_cause  TEXT,
    notes            TEXT,
    reviewer         TEXT    NOT NULL,
    reviewed_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX investigation_reviews_incident_id_idx ON investigation_reviews (incident_id);
CREATE INDEX investigation_reviews_run_id_idx      ON investigation_reviews (run_id);
CREATE INDEX investigation_reviews_evidence_id_idx ON investigation_reviews (evidence_id);

CREATE TABLE report_feedback (
    id           TEXT PRIMARY KEY,
    report_id    TEXT NOT NULL REFERENCES reports(id) ON DELETE CASCADE,
    rating       TEXT NOT NULL
        CHECK (rating IN ('useful', 'not_useful', 'wrong', 'missing_context')),
    comments     TEXT,
    reviewer     TEXT NOT NULL,
    reviewed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX report_feedback_report_id_idx ON report_feedback (report_id);

-- Catalog, policy, and context immutability

CREATE FUNCTION reject_telemetry_catalog_revision_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'telemetry catalog revisions are immutable';
END;
$$;

CREATE TRIGGER telemetry_catalog_revisions_immutable
BEFORE UPDATE OR DELETE ON telemetry_catalog_revisions
FOR EACH ROW
EXECUTE FUNCTION reject_telemetry_catalog_revision_mutation();

CREATE FUNCTION reject_investigation_catalog_repin()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.catalog_revision_id IS NOT NULL
       AND NEW.catalog_revision_id IS DISTINCT FROM OLD.catalog_revision_id THEN
        RAISE EXCEPTION 'an investigation catalog revision cannot be changed';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER investigation_runs_catalog_revision_immutable
BEFORE UPDATE OF catalog_revision_id ON investigation_runs
FOR EACH ROW
EXECUTE FUNCTION reject_investigation_catalog_repin();

CREATE FUNCTION protect_investigation_policy_version()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'investigation policy versions are retained';
    END IF;
    IF (to_jsonb(OLD) - 'enabled') IS DISTINCT FROM (to_jsonb(NEW) - 'enabled') THEN
        RAISE EXCEPTION 'publish a new investigation policy version to change its content';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER investigation_policies_version_immutable
BEFORE UPDATE OR DELETE ON investigation_policies
FOR EACH ROW EXECUTE FUNCTION protect_investigation_policy_version();

CREATE FUNCTION protect_investigation_context_snapshot()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'investigation context snapshots are immutable';
    END IF;
    IF TG_OP = 'DELETE' THEN
        IF EXISTS (SELECT 1 FROM investigation_runs WHERE id = OLD.run_id) THEN
            RAISE EXCEPTION 'cannot delete a context snapshot while its run exists';
        END IF;
        RETURN OLD;
    END IF;
    PERFORM 1 FROM investigation_runs
    WHERE id = NEW.run_id AND run_kind = 'investigation'
      AND catalog_revision_id = NEW.catalog_revision_id
      AND status IN ('queued', 'running', 'failed_retryable')
      AND prompt_context_audit IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'context must use the run catalog before the first model audit';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER investigation_context_snapshot_guard
BEFORE INSERT OR UPDATE OR DELETE ON investigation_context_snapshots
FOR EACH ROW EXECUTE FUNCTION protect_investigation_context_snapshot();

CREATE FUNCTION verify_investigation_snapshot_audit()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    pinned_hash TEXT;
BEGIN
    SELECT context_hash INTO pinned_hash
    FROM investigation_context_snapshots WHERE run_id = NEW.id;
    IF FOUND AND (
        (NEW.prompt_context_audit #>> '{first,context_snapshot_hash}') IS DISTINCT FROM pinned_hash
        OR (NEW.prompt_context_audit #>> '{latest,context_snapshot_hash}') IS DISTINCT FROM pinned_hash
    ) THEN
        RAISE EXCEPTION 'prompt audit must reference the pinned investigation context';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER investigation_snapshot_audit_guard
BEFORE UPDATE OF prompt_context_audit ON investigation_runs
FOR EACH ROW EXECUTE FUNCTION verify_investigation_snapshot_audit();
