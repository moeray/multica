package main

import (
	"context"
	"strings"
	"testing"
)

func TestReviewDedupeBackfillFailsClosedOnAppKey(t *testing.T) {
	mp880TestDatabaseURL(t)
	t.Run("fail-closed", func(t *testing.T) {
		_, pool, schema := openMP880Scratch(t)
		ctx := context.Background()
		createReviewDedupeFixture(t, ctx, pool)
		if _, err := pool.Exec(ctx,
			`INSERT INTO schema_migrations(version) VALUES ('778_review_task_dedupe_schema')`,
		); err != nil {
			t.Fatalf("seed 778 ledger: %v", err)
		}
		if _, err := pool.Exec(ctx, `
			CREATE INDEX idx_agent_task_queue_review_dedupe_key_v2
			ON agent_task_queue (dedupe_key)
			WHERE dedupe_key IS NOT NULL
			  AND status IN ('queued', 'deferred', 'dispatched', 'running', 'waiting_local_directory')
		`); err != nil {
			t.Fatalf("create non-unique v2 index: %v", err)
		}
		const issueID = "11111111-1111-1111-1111-111111111111"
		const agentID = "22222222-2222-2222-2222-222222222222"
		const assigneeID = "33333333-3333-3333-3333-333333333333"
		const reviewKey = "review:" + issueID + ":" + agentID + ":1"
		if _, err := pool.Exec(ctx,
			`INSERT INTO issue(id, status, assignee_id, review_generation) VALUES ($1, 'in_review', $2, 1)`,
			issueID, assigneeID,
		); err != nil {
			t.Fatalf("insert issue: %v", err)
		}
		if _, err := pool.Exec(ctx, `
			INSERT INTO agent_task_queue(agent_id, issue_id, status, dedupe_key, workflow_step, trigger_evidence_kind)
			VALUES ($1, $2, 'queued', $3, 'in_review', 'issue_wakeup')
		`, agentID, issueID, reviewKey); err != nil {
			t.Fatalf("insert active review row: %v", err)
		}

		files := realMigrationFilesForVersions(t, "up",
			"778_review_task_dedupe_schema",
			"779_review_task_dedupe_backfill",
			"780_agent_task_review_dedupe_key_index",
			"781_review_task_deferred_retry_cleanup",
			"782_agent_task_review_dedupe_key_index_v2",
			"783_drop_agent_task_review_dedupe_key_v1",
			"784_chat_message_context_task_id",
			"785_chat_message_context_task_index",
		)
		err := runMigrations(ctx, pool, runOptions{
			Direction:             "up",
			Files:                 files,
			Hooks:                 hooksForDirection("up"),
			Conditions:            upMigrationConditions,
			SchemaMigrationsTable: schema + ".schema_migrations",
			AdvisoryLockKey:       912345682,
		})
		if err == nil || !strings.Contains(err.Error(), "reconcile") {
			t.Fatalf("run error = %v, want reconcile", err)
		}
		var has778, has779 bool
		if err := pool.QueryRow(ctx,
			`SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version = '778_review_task_dedupe_schema'),
			        EXISTS(SELECT 1 FROM schema_migrations WHERE version = '779_review_task_dedupe_backfill')`,
		).Scan(&has778, &has779); err != nil {
			t.Fatalf("read ledger: %v", err)
		}
		if !has778 || has779 {
			t.Fatalf("ledger 778=%v 779=%v, want true/false", has778, has779)
		}
		var currentKey string
		if err := pool.QueryRow(ctx,
			`SELECT dedupe_key FROM agent_task_queue WHERE issue_id = $1 AND agent_id = $2`,
			issueID, agentID,
		).Scan(&currentKey); err != nil {
			t.Fatalf("read review key: %v", err)
		}
		if currentKey != reviewKey {
			t.Fatalf("dedupe_key = %q, want unchanged %q", currentKey, reviewKey)
		}
		var unique bool
		if err := pool.QueryRow(ctx, `
			SELECT COALESCE((
				SELECT i.indisunique FROM pg_index i
				WHERE i.indexrelid = to_regclass('idx_agent_task_queue_review_dedupe_key_v2')
			), false)
		`).Scan(&unique); err != nil {
			t.Fatalf("read v2 uniqueness: %v", err)
		}
		if unique {
			t.Fatal("v2 index became unique despite fail-closed")
		}
	})

	t.Run("replay-from-779", func(t *testing.T) {
		_, pool, schema := openMP880Scratch(t)
		ctx := context.Background()
		createReviewDedupeFixture(t, ctx, pool)
		if _, err := pool.Exec(ctx,
			`INSERT INTO schema_migrations(version) VALUES ('778_review_task_dedupe_schema')`,
		); err != nil {
			t.Fatalf("seed 778 ledger: %v", err)
		}
		const issueID = "44444444-4444-4444-4444-444444444444"
		const agentID = "55555555-5555-5555-5555-555555555555"
		const assigneeID = "66666666-6666-6666-6666-666666666666"
		if _, err := pool.Exec(ctx,
			`INSERT INTO issue(id, status, assignee_id, review_generation) VALUES ($1, 'in_review', $2, 1)`,
			issueID, assigneeID,
		); err != nil {
			t.Fatalf("insert issue: %v", err)
		}
		if _, err := pool.Exec(ctx, `
			INSERT INTO agent_task_queue(agent_id, issue_id, status, workflow_step, trigger_evidence_kind)
			VALUES ($1, $2, 'queued', 'in_review', 'issue_wakeup')
		`, agentID, issueID); err != nil {
			t.Fatalf("insert review row: %v", err)
		}

		files := realMigrationFilesForVersions(t, "up",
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
			Files:                 files,
			Hooks:                 hooksForDirection("up"),
			Conditions:            upMigrationConditions,
			SchemaMigrationsTable: schema + ".schema_migrations",
			AdvisoryLockKey:       912345683,
		}); err != nil {
			t.Fatalf("replay-from-779: %v", err)
		}
		var ledger int
		if err := pool.QueryRow(ctx, `SELECT count(*) FROM schema_migrations`).Scan(&ledger); err != nil {
			t.Fatalf("count ledger: %v", err)
		}
		if ledger != 8 {
			t.Fatalf("ledger rows = %d, want 8", ledger)
		}
		var key string
		if err := pool.QueryRow(ctx,
			`SELECT dedupe_key FROM agent_task_queue WHERE issue_id = $1 AND agent_id = $2`,
			issueID, agentID,
		).Scan(&key); err != nil {
			t.Fatalf("read backfilled key: %v", err)
		}
		if key != "review:"+issueID+":"+agentID+":1" {
			t.Fatalf("backfilled key = %q", key)
		}
		conn, err := pool.Acquire(ctx)
		if err != nil {
			t.Fatalf("acquire conn: %v", err)
		}
		defer conn.Release()
		if usable, err := reviewDedupeIndexUsable(ctx, conn, reviewDedupeV2Index); err != nil || !usable {
			t.Fatalf("v2 usable = %v, err=%v", usable, err)
		}
		if reviewDedupeIndexExists(t, ctx, pool, "idx_agent_task_queue_review_dedupe_key") {
			t.Fatal("v1 index still exists")
		}
		var contextColumn int
		if err := pool.QueryRow(ctx, `
			SELECT count(*) FROM information_schema.columns
			WHERE table_schema = current_schema() AND table_name = 'chat_message' AND column_name = 'context_task_id'
		`).Scan(&contextColumn); err != nil || contextColumn != 1 {
			t.Fatalf("context_task_id count = %d, err=%v", contextColumn, err)
		}
		if !reviewDedupeIndexExists(t, ctx, pool, "idx_chat_message_context_task") {
			t.Fatal("chat context index missing")
		}
	})
}
