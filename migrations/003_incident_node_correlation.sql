-- Node associations are observed independently of incident lifecycle.
CREATE TABLE incident_node_intervals (
    incident_id     TEXT        NOT NULL REFERENCES incidents(id) ON DELETE CASCADE,
    environment     TEXT        NOT NULL,
    cluster         TEXT        NOT NULL CHECK (char_length(cluster) BETWEEN 1 AND 512),
    node            TEXT        NOT NULL CHECK (char_length(node) BETWEEN 1 AND 512),
    started_at      TIMESTAMPTZ NOT NULL,
    last_observed_at TIMESTAMPTZ NOT NULL,
    ended_at        TIMESTAMPTZ,
    event_id        TEXT        NOT NULL REFERENCES events(id) ON DELETE RESTRICT,
    source          TEXT        NOT NULL CHECK (source IN ('alert_label', 'kube_pod_info', 'node_uname_info')),
    PRIMARY KEY (incident_id, started_at),
    CHECK (last_observed_at >= started_at),
    CHECK (ended_at IS NULL OR ended_at >= started_at)
);

CREATE UNIQUE INDEX incident_node_intervals_open_idx
    ON incident_node_intervals (incident_id) WHERE ended_at IS NULL;

CREATE INDEX incident_node_intervals_scope_idx
    ON incident_node_intervals (environment, cluster, node, started_at);

CREATE FUNCTION record_incident_node_observation(
    p_incident_id TEXT, p_event_id TEXT, p_cluster TEXT, p_node TEXT, p_source TEXT
) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    v_environment TEXT;
    v_at TIMESTAMPTZ;
    v_current incident_node_intervals%ROWTYPE;
BEGIN
    -- The incident lock serializes observations with firing and recovery updates.
    SELECT i.environment, e.occurred_at INTO v_environment, v_at
    FROM incidents i
    JOIN incident_events ie ON ie.incident_id = i.id
    JOIN events e ON e.id = ie.event_id
    WHERE i.id = p_incident_id AND e.id = p_event_id AND e.status = 'firing'
      AND i.status IN ('open', 'investigating')
    FOR UPDATE OF i;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT * INTO v_current
    FROM incident_node_intervals
    WHERE incident_id = p_incident_id AND ended_at IS NULL;

    IF FOUND THEN
        IF v_at <= v_current.last_observed_at THEN
            RETURN;
        END IF;
        IF v_current.cluster = p_cluster AND v_current.node = p_node THEN
            UPDATE incident_node_intervals SET last_observed_at = v_at
            WHERE incident_id = p_incident_id AND ended_at IS NULL;
            RETURN;
        END IF;
        UPDATE incident_node_intervals SET ended_at = v_at
        WHERE incident_id = p_incident_id AND ended_at IS NULL;
    ELSIF EXISTS (
        SELECT 1 FROM incident_node_intervals
        WHERE incident_id = p_incident_id AND (ended_at > v_at OR started_at >= v_at)
    ) THEN
        RETURN;
    END IF;

    INSERT INTO incident_node_intervals
        (incident_id, environment, cluster, node, started_at, last_observed_at, event_id, source)
    VALUES (p_incident_id, v_environment, p_cluster, p_node, v_at, v_at, p_event_id, p_source);
END;
$$;

CREATE FUNCTION close_incident_node_interval() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    UPDATE incident_node_intervals
    SET ended_at = GREATEST(started_at, COALESCE(NEW.resolved_at, NEW.updated_at))
    WHERE incident_id = NEW.id AND ended_at IS NULL;
    RETURN NEW;
END;
$$;

CREATE TRIGGER close_incident_node_interval_on_recovery
AFTER UPDATE OF status ON incidents
FOR EACH ROW WHEN (OLD.status IN ('open', 'investigating') AND NEW.status IN ('resolved', 'suppressed'))
EXECUTE FUNCTION close_incident_node_interval();

-- Read either side by incident_id. A null end means both associations are open.
CREATE VIEW incident_node_correlations AS
SELECT a.incident_id,
       b.incident_id AS related_incident_id,
       a.environment,
       a.cluster,
       a.node,
       GREATEST(a.started_at, b.started_at) AS overlap_started_at,
       LEAST(a.ended_at, b.ended_at) AS overlap_ended_at,
       a.event_id,
       b.event_id AS related_event_id,
       a.source,
       b.source AS related_source
FROM incident_node_intervals a
JOIN incident_node_intervals b
  ON a.environment = b.environment AND a.cluster = b.cluster AND a.node = b.node
 AND a.incident_id <> b.incident_id
 AND GREATEST(a.started_at, b.started_at) < COALESCE(LEAST(a.ended_at, b.ended_at), 'infinity')
JOIN incidents i ON i.id = a.incident_id
JOIN incidents related ON related.id = b.incident_id AND related.identity_key <> i.identity_key;
