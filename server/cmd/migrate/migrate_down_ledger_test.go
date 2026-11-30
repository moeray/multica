package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/multica-ai/multica/server/internal/migrations"
)

func TestDownLedgerPreservesRowsWithoutDownFiles(t *testing.T) {
	_, pool, schema := openMP880Scratch(t)
	ctx := context.Background()
	schemaIdent := pgx.Identifier{schema}.Sanitize()
	if _, err := pool.Exec(ctx, fmt.Sprintf(`
		CREATE TABLE %s.mp880_down_marker (version TEXT PRIMARY KEY);
		CREATE TABLE %s.schema_migrations (
			version TEXT PRIMARY KEY,
			applied_at TIMESTAMPTZ NOT NULL DEFAULT now()
		);
	`, schemaIdent, schemaIdent)); err != nil {
		t.Fatalf("create down-ledger fixture: %v", err)
	}

	upVersions, err := migrations.AllVersions()
	if err != nil {
		t.Fatalf("AllVersions: %v", err)
	}
	downFiles, err := migrations.Files("down")
	if err != nil {
		t.Fatalf("Files(down): %v", err)
	}
	if len(upVersions) != 803 || len(downFiles) != 803 {
		t.Fatalf("version counts = up:%d down:%d, want 803/803", len(upVersions), len(downFiles))
	}

	dir := t.TempDir()
	var tempDown []string
	for _, source := range downFiles {
		name := filepath.Base(source)
		target := filepath.Join(dir, name)
		body := "SELECT 1;\n"
		switch name {
		case "754_issue_stage_blockers_skip_top_level.down.sql":
			body = fmt.Sprintf("INSERT INTO %s.mp880_down_marker(version) VALUES ('754');\n", schemaIdent)
		case "755_task_usage_hourly_rollup_hour_key.down.sql":
			body = fmt.Sprintf("INSERT INTO %s.mp880_down_marker(version) VALUES ('755');\n", schemaIdent)
		}
		if err := os.WriteFile(target, []byte(body), 0o600); err != nil {
			t.Fatalf("write down file %s: %v", name, err)
		}
		tempDown = append(tempDown, target)
	}

	legacyStems := []string{
		"583_channel_installation_inbox_purpose",
		"584_channel_installation_inbox_member_index",
		"585_inbox_lark_destination",
		"586_inbox_lark_destination_member_index",
		"587_inbox_lark_delivery",
		"588_inbox_lark_delivery_idempotency_index",
		"589_inbox_lark_delivery_due_index",
		"590_inbox_lark_delivery_member_index",
		"591_inbox_lark_delivery_target_index",
		"592_autopilot_execution_mode_message",
		"593_inbox_item_autopilot_message",
		"594_inbox_item_dedupe_key_index",
		"595_channel_chat_session_history",
		"596_channel_chat_active_session_index",
		"597_chat_message_agent_message",
		"598_chat_message_dedupe_key_index",
		"599_review_task_dedupe_schema",
		"600_review_task_dedupe_backfill",
		"601_agent_task_review_dedupe_key_index",
		"602_review_task_deferred_retry_cleanup",
		"603_agent_task_review_dedupe_key_index_v2",
		"604_drop_agent_task_review_dedupe_key_v1",
		"605_chat_message_context_task_id",
		"606_chat_message_context_task_index",
	}
	ledger := append(append([]string{}, upVersions...), legacyStems...)
	if _, err := pool.Exec(ctx,
		`INSERT INTO schema_migrations(version) SELECT unnest($1::text[])`,
		ledger,
	); err != nil {
		t.Fatalf("seed down ledger: %v", err)
	}

	conditions := map[string]migrationCondition{
		"755_task_usage_hourly_rollup_hour_key": skipMigration("forward-only"),
	}
	if err := runMigrations(ctx, pool, runOptions{
		Direction:             "down",
		Files:                 tempDown,
		Hooks:                 nil,
		Conditions:            conditions,
		SchemaMigrationsTable: schema + ".schema_migrations",
		AdvisoryLockKey:       912345681,
	}); err != nil {
		t.Fatalf("down traversal: %v", err)
	}

	var remaining int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&remaining); err != nil {
		t.Fatalf("count remaining ledger: %v", err)
	}
	if remaining != 24 {
		t.Fatalf("remaining ledger rows = %d, want 24", remaining)
	}
	var diskRows int
	if err := pool.QueryRow(ctx,
		`SELECT count(*) FROM schema_migrations WHERE version = ANY($1::text[])`,
		upVersions,
	).Scan(&diskRows); err != nil {
		t.Fatalf("count on-disk ledger rows: %v", err)
	}
	if diskRows != 0 {
		t.Fatalf("on-disk ledger rows remaining = %d, want 0", diskRows)
	}
	var legacyRows int
	if err := pool.QueryRow(ctx,
		`SELECT count(*) FROM schema_migrations WHERE version = ANY($1::text[])`,
		legacyStems,
	).Scan(&legacyRows); err != nil {
		t.Fatalf("count legacy ledger rows: %v", err)
	}
	if legacyRows != 24 {
		t.Fatalf("legacy ledger rows = %d, want 24", legacyRows)
	}
	var markers []string
	rows, err := pool.Query(ctx, fmt.Sprintf(`SELECT version FROM %s.mp880_down_marker`, schemaIdent))
	if err != nil {
		t.Fatalf("read down markers: %v", err)
	}
	defer rows.Close()
	for rows.Next() {
		var version string
		if err := rows.Scan(&version); err != nil {
			t.Fatalf("scan down marker: %v", err)
		}
		markers = append(markers, version)
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("iterate down markers: %v", err)
	}
	if len(markers) != 1 || markers[0] != "754" {
		t.Fatalf("down markers = %v, want [754]", markers)
	}
}
