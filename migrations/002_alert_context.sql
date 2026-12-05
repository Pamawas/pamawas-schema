-- Alert context from the source rule.
--
-- A source alert carries two identities: the condition (`alertname`, stored as
-- events.title) and what the rule actually observed (`annotations.summary`,
-- `annotations.description`, `annotations.value`). Only the first was kept, so
-- notifications and report cards could say "Kubernetes Node Not Ready" but not
-- "Nodes Not Ready in kube_cluster: 1" or "There are currently 1 nodes not in
-- the Ready state."
--
-- Events keep the normalized values at ingest time. Incidents copy the latest
-- non-empty values from their events, so the report path does not have to read
-- or parse a source-specific raw payload.

ALTER TABLE events
    ADD COLUMN alert_summary     TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_description TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_value       TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_source_url  TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_silence_url TEXT NOT NULL DEFAULT '';

ALTER TABLE incidents
    ADD COLUMN alert_summary     TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_description TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_value       TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_source_url  TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_silence_url TEXT NOT NULL DEFAULT '',
    ADD COLUMN alert_labels      JSONB NOT NULL DEFAULT '{}'::jsonb;

ALTER TABLE incidents
    ADD CONSTRAINT incidents_alert_labels_object_check
        CHECK (jsonb_typeof(alert_labels) = 'object');
