package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5/pgxpool"
)

func createReviewDedupeFixture(t *testing.T, ctx context.Context, pool *pgxpool.Pool) {
	t.Helper()
	statements := []string{
		`CREATE TABLE issue (
			id UUID PRIMARY KEY,
			status TEXT NOT NULL,
			assignee_id UUID,
			review_generation BIGINT NOT NULL DEFAULT 0
		)`,
		`CREATE TABLE agent_task_queue (
			id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
			agent_id UUID NOT NULL,
			issue_id UUID NOT NULL,
			status TEXT NOT NULL,
			created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
			completed_at TIMESTAMPTZ,
			fire_at TIMESTAMPTZ,
			failure_reason TEXT,
			context JSONB,
			dedupe_key TEXT,
			workflow_step TEXT,
			trigger_evidence_kind TEXT,
			trigger_comment_id UUID,
			comment_thread_id UUID
		)`,
		`CREATE TABLE chat_message (
			id UUID PRIMARY KEY,
			chat_session_id UUID
		)`,
		`CREATE TABLE schema_migrations (
			version TEXT PRIMARY KEY,
			applied_at TIMESTAMPTZ NOT NULL DEFAULT now()
		)`,
	}
	for _, statement := range statements {
		if _, err := pool.Exec(ctx, statement); err != nil {
			t.Fatalf("create fixture: %v", err)
		}
	}
}

func applyLegacyReviewMigrations(t *testing.T, ctx context.Context, pool *pgxpool.Pool) {
	t.Helper()
	stems := []string{
		"599_review_task_dedupe_schema",
		"600_review_task_dedupe_backfill",
		"601_agent_task_review_dedupe_key_index",
		"602_review_task_deferred_retry_cleanup",
		"603_agent_task_review_dedupe_key_index_v2",
		"604_drop_agent_task_review_dedupe_key_v1",
		"605_chat_message_context_task_id",
		"606_chat_message_context_task_index",
	}
	for _, stem := range stems {
		raw, err := os.ReadFile(filepath.Join("testdata", "mp880_legacy_599_606", stem+".up.sql"))
		if err != nil {
			t.Fatalf("read legacy %s: %v", stem, err)
		}
		if _, err := pool.Exec(ctx, string(raw)); err != nil {
			t.Fatalf("apply legacy %s: %v", stem, err)
		}
	}
}

func reviewDedupeIndexExists(t *testing.T, ctx context.Context, pool *pgxpool.Pool, name string) bool {
	t.Helper()
	var exists bool
	if err := pool.QueryRow(ctx, "SELECT to_regclass($1) IS NOT NULL", name).Scan(&exists); err != nil {
		t.Fatalf("check index %s: %v", name, err)
	}
	return exists
}

func TestReviewDedupeRenumberedReplay(t *testing.T) {
	_, pool, schema := openMP880Scratch(t)
	ctx := context.Background()
	createReviewDedupeFixture(t, ctx, pool)
	applyLegacyReviewMigrations(t, ctx, pool)

	legacyStems := []string{
		"599_review_task_dedupe_schema",
		"600_review_task_dedupe_backfill",
		"601_agent_task_review_dedupe_key_index",
		"602_review_task_deferred_retry_cleanup",
		"603_agent_task_review_dedupe_key_index_v2",
		"604_drop_agent_task_review_dedupe_key_v1",
		"605_chat_message_context_task_id",
		"606_chat_message_context_task_index",
	}
	if _, err := pool.Exec(ctx,
		`INSERT INTO schema_migrations(version) SELECT unnest($1::text[])`,
		legacyStems,
	); err != nil {
		t.Fatalf("seed legacy ledger: %v", err)
	}

	stage1 := realMigrationFilesForVersions(t, "up",
		"778_review_task_dedupe_schema",
		"779_review_task_dedupe_backfill",
		"780_agent_task_review_dedupe_key_index",
		"781_review_task_deferred_retry_cleanup",
		"782_agent_task_review_dedupe_key_index_v2",
	)
	if err := runMigrations(ctx, pool, runOptions{
		Direction:             "up",
		Files:                 stage1,
		Hooks:                 hooksForDirection("up"),
		Conditions:            upMigrationConditions,
		SchemaMigrationsTable: schema + ".schema_migrations",
		AdvisoryLockKey:       912345678,
	}); err != nil {
		t.Fatalf("stage 1 replay: %v", err)
	}
	conn, err := pool.Acquire(ctx)
	if err != nil {
		t.Fatalf("acquire conn: %v", err)
	}
	defer conn.Release()
	if usable, err := reviewDedupeIndexUsable(ctx, conn, reviewDedupeV1Index); err != nil || !usable {
		t.Fatalf("v1 usable after stage 1 = %v, err=%v", usable, err)
	}
	if usable, err := reviewDedupeIndexUsable(ctx, conn, reviewDedupeV2Index); err != nil || !usable {
		t.Fatalf("v2 usable after stage 1 = %v, err=%v", usable, err)
	}

	stage2 := realMigrationFilesForVersions(t, "up",
		"783_drop_agent_task_review_dedupe_key_v1",
		"784_chat_message_context_task_id",
		"785_chat_message_context_task_index",
	)
	if err := runMigrations(ctx, pool, runOptions{
		Direction:             "up",
		Files:                 stage2,
		Hooks:                 hooksForDirection("up"),
		Conditions:            upMigrationConditions,
		SchemaMigrationsTable: schema + ".schema_migrations",
		AdvisoryLockKey:       912345679,
	}); err != nil {
		t.Fatalf("stage 2 replay: %v", err)
	}
	if reviewDedupeIndexExists(t, ctx, pool, "idx_agent_task_queue_review_dedupe_key") {
		t.Fatal("v1 index still exists after stage 2")
	}
	if usable, err := reviewDedupeIndexUsable(ctx, conn, reviewDedupeV2Index); err != nil || !usable {
		t.Fatalf("v2 usable after stage 2 = %v, err=%v", usable, err)
	}
	var contextColumn int
	if err := pool.QueryRow(ctx, `
		SELECT count(*) FROM information_schema.columns
		WHERE table_schema = current_schema() AND table_name = 'chat_message' AND column_name = 'context_task_id'
	`).Scan(&contextColumn); err != nil || contextColumn != 1 {
		t.Fatalf("chat_message.context_task_id count = %d, err=%v", contextColumn, err)
	}
	if !reviewDedupeIndexExists(t, ctx, pool, "idx_chat_message_context_task") {
		t.Fatal("chat message context index is missing")
	}

	all := realMigrationFilesForVersions(t, "up",
		"778_review_task_dedupe_schema",
		"779_review_task_dedupe_backfill",
		"780_agent_task_review_dedupe_key_index",
		"781_review_task_deferred_retry_cleanup",
		"782_agent_task_review_dedupe_key_index_v2",
		"783_drop_agent_task_review_dedupe_key_v1",
		"784_chat_message_context_task_id",
		"785_chat_message_context_task_index",
	)
	if err := runMigrations(ctx, pool, runOptions{
		Direction:             "up",
		Files:                 all,
		Hooks:                 hooksForDirection("up"),
		Conditions:            upMigrationConditions,
		SchemaMigrationsTable: schema + ".schema_migrations",
		AdvisoryLockKey:       912345680,
	}); err != nil {
		t.Fatalf("idempotent replay: %v", err)
	}
	var ledger int
	if err := pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&ledger); err != nil {
		t.Fatalf("count ledger: %v", err)
	}
	if ledger != 16 {
		t.Fatalf("ledger rows = %d, want 16", ledger)
	}
	for _, stem := range legacyStems {
		var exists bool
		if err := pool.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version = $1)`, stem).Scan(&exists); err != nil || !exists {
			t.Fatalf("legacy ledger %s = %v, err=%v", stem, exists, err)
		}
	}
	if strings.TrimSpace(schema) == "" {
		t.Fatal("scratch schema is empty")
	}
}
