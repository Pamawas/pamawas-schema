-- Freeze the bounded, typed initial context of a full investigation before
-- its first model turn. Tool checkpoints can still advance independently.
CREATE TABLE investigation_context_snapshots (
    run_id              TEXT        PRIMARY KEY REFERENCES investigation_runs(id) ON DELETE CASCADE,
    catalog_revision_id TEXT        NOT NULL REFERENCES telemetry_catalog_revisions(id),
    context_hash        TEXT        NOT NULL CHECK (context_hash ~ '^[0-9a-f]{64}$'),
    context             JSONB       NOT NULL CHECK (
        jsonb_typeof(context) = 'object' AND octet_length(context::text) <= 262144
    ),
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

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
