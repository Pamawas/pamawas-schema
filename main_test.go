package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/DATA-DOG/go-sqlmock"
)

func TestNewMigrationRunnerLoadsEmbeddedMigration(t *testing.T) {
	db, _, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()

	runner, err := NewMigrationRunner(db, "", true)
	if err != nil {
		t.Fatal(err)
	}
	if len(runner.migrations) == 0 || runner.migrations[0].Version != "001_baseline" || !strings.Contains(runner.migrations[0].SQL, "CREATE TABLE") {
		t.Fatalf("unexpected migrations: %#v", runner.migrations)
	}
}

func TestNewMigrationRunnerLoadsSortedSQLFilesOnly(t *testing.T) {
	dir := t.TempDir()
	for name, contents := range map[string]string{
		"010_last.sql":  "SELECT 10;",
		"002_first.sql": "SELECT 2;",
		"README.md":     "ignore",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(contents), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(dir, "003_dir.sql"), 0o700); err != nil {
		t.Fatal(err)
	}
	db, _, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()

	runner, err := NewMigrationRunner(db, dir, false)
	if err != nil {
		t.Fatal(err)
	}
	if got := []string{runner.migrations[0].Version, runner.migrations[1].Version}; got[0] != "002_first" || got[1] != "010_last" {
		t.Fatalf("order = %v", got)
	}
}

func TestNewMigrationRunnerReportsMissingDirectory(t *testing.T) {
	db, _, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	_, err = NewMigrationRunner(db, filepath.Join(t.TempDir(), "missing"), false)
	if err == nil || !strings.Contains(err.Error(), "failed to read migrations directory") {
		t.Fatalf("error = %v", err)
	}
}

func TestRunAppliesPendingAndSkipsAppliedMigration(t *testing.T) {
	db, mock, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	runner := &MigrationRunner{db: db, migrations: []Migration{{Version: "001", SQL: "SELECT 1"}, {Version: "002", SQL: "SELECT 2"}}}
	mock.ExpectExec("CREATE TABLE IF NOT EXISTS schema_migrations").WillReturnResult(sqlmock.NewResult(0, 0))
	mock.ExpectQuery("SELECT version FROM schema_migrations").WillReturnRows(sqlmock.NewRows([]string{"version"}).AddRow("001"))
	mock.ExpectBegin()
	mock.ExpectExec(regexp.QuoteMeta("SELECT 2")).WillReturnResult(sqlmock.NewResult(0, 1))
	mock.ExpectExec(regexp.QuoteMeta("INSERT INTO schema_migrations (version) VALUES ($1)")).WithArgs("002").WillReturnResult(sqlmock.NewResult(0, 1))
	mock.ExpectCommit()

	if err := runner.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := mock.ExpectationsWereMet(); err != nil {
		t.Fatal(err)
	}
}

func TestRunRollsBackWhenMigrationFails(t *testing.T) {
	db, mock, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	runner := &MigrationRunner{db: db, migrations: []Migration{{Version: "001", SQL: "bad sql"}}}
	mock.ExpectExec("CREATE TABLE IF NOT EXISTS schema_migrations").WillReturnResult(sqlmock.NewResult(0, 0))
	mock.ExpectQuery("SELECT version FROM schema_migrations").WillReturnRows(sqlmock.NewRows([]string{"version"}))
	mock.ExpectBegin()
	mock.ExpectExec("bad sql").WillReturnError(errors.New("syntax error"))
	mock.ExpectRollback()

	err = runner.Run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "failed to execute migration 001") {
		t.Fatalf("error = %v", err)
	}
	if err := mock.ExpectationsWereMet(); err != nil {
		t.Fatal(err)
	}
}

func TestGetAppliedMigrationsTreatsQueryFailureAsEmpty(t *testing.T) {
	db, mock, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	mock.ExpectQuery("SELECT version").WillReturnError(errors.New("missing table"))

	got, err := (&MigrationRunner{db: db}).getAppliedMigrations(context.Background())
	if err != nil || len(got) != 0 {
		t.Fatalf("got=%v err=%v", got, err)
	}
}

func TestHealthHandlerReportsPendingMigrations(t *testing.T) {
	db, mock, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	runner := &MigrationRunner{db: db, migrations: []Migration{{Version: "001"}, {Version: "002"}}}
	mock.ExpectQuery("SELECT version").WillReturnRows(sqlmock.NewRows([]string{"version"}).AddRow("001"))
	recorder := httptest.NewRecorder()

	runner.healthHandler(recorder, httptest.NewRequestWithContext(context.Background(), http.MethodGet, "/healthz", nil))

	var response HealthResponse
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if recorder.Code != http.StatusOK || response.Status != "pending_migrations" || len(response.Pending) != 1 || response.Pending[0] != "002" || len(response.Migrations) != 1 || response.Timestamp == "" {
		t.Fatalf("status=%d response=%#v", recorder.Code, response)
	}
}

func TestMapKeysReturnsSortedKeys(t *testing.T) {
	got := mapKeys(map[string]bool{"z": true, "a": true, "m": false})
	if strings.Join(got, ",") != "a,m,z" {
		t.Fatalf("mapKeys = %v", got)
	}
}

func TestEmbeddedMigrationsContainUsableMVPDataModel(t *testing.T) {
	db, _, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()

	runner, err := NewMigrationRunner(db, "", true)
	if err != nil {
		t.Fatal(err)
	}

	var baseline string
	for _, migration := range runner.migrations {
		if migration.Version == "001_baseline" {
			baseline = migration.SQL
			break
		}
	}
	if baseline == "" {
		t.Fatal("embedded baseline is missing")
	}
	for _, snippet := range []string{
		"CREATE TABLE events", "events_condition_ref_object_check",
		"CREATE TABLE incidents", "identity_key", "incidents_open_identity_key_idx",
		"CREATE TABLE incident_events", "CREATE TABLE correlation_decisions",
		"CREATE TABLE telemetry_catalog_entries", "CREATE TABLE telemetry_catalog_revisions",
		"CREATE TABLE telemetry_catalog_sync_state", "lease_token",
		"CREATE TABLE investigation_policies", "investigation_runs_recommendation_policy_fkey", "MATCH FULL",
		"CREATE TABLE investigation_runs", "investigation_runs_run_kind_check", "prompt_context_audit",
		"CREATE TABLE tool_executions", "CREATE TABLE investigation_context_snapshots",
		"CREATE TABLE evidence", "evidence_type_check", "'recommendation'", "evidence_source_check",
		"CREATE TABLE stale_verifications", "idx_stale_verifications_run_id",
		"CREATE TABLE investigation_outbox", "CREATE TABLE investigation_outbox_dead_letter",
		"CREATE TABLE report_requests", "report_requests_incident_id_idx",
		"CREATE TABLE reports", "discord_payload", "CREATE TABLE report_incidents", "idx_report_incidents_run_id",
		"CREATE TABLE delivery_attempts", "CREATE TABLE idempotency_records",
		"CREATE TABLE investigation_reviews", "CREATE TABLE report_feedback",
		"CREATE TRIGGER telemetry_catalog_revisions_immutable",
		"CREATE TRIGGER investigation_runs_catalog_revision_immutable",
		"CREATE TRIGGER investigation_policies_version_immutable",
		"CREATE TRIGGER investigation_context_snapshot_guard",
		"CREATE TRIGGER investigation_snapshot_audit_guard",
	} {
		if !strings.Contains(baseline, snippet) {
			t.Errorf("baseline missing %q", snippet)
		}
	}
}

func TestRunRejectsOldMigrationHistoryBeforeApplyingBaseline(t *testing.T) {
	db, mock, err := sqlmock.New()
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if closeErr := db.Close(); closeErr != nil {
			t.Logf("failed to close db: %v", closeErr)
		}
	}()
	runner, err := NewMigrationRunner(db, "", true)
	if err != nil {
		t.Fatal(err)
	}
	mock.ExpectExec("CREATE TABLE IF NOT EXISTS schema_migrations").WillReturnResult(sqlmock.NewResult(0, 0))
	mock.ExpectQuery("SELECT version FROM schema_migrations").
		WillReturnRows(sqlmock.NewRows([]string{"version"}).AddRow("001_init"))

	err = runner.Run(context.Background())
	if err == nil || !strings.Contains(err.Error(), "requires a fresh Pamawas database") {
		t.Fatalf("error = %v", err)
	}
	if err := mock.ExpectationsWereMet(); err != nil {
		t.Fatal(err)
	}
}
