package main

import (
	"context"
	"os"
	"testing"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/multica-ai/multica/server/internal/migrations"
)

func mp880TestDatabaseURL(t *testing.T) string {
	t.Helper()
	dbURL := os.Getenv("MP880_TEST_DATABASE_URL")
	if dbURL == "" {
		t.Skip("MP880_TEST_DATABASE_URL is not set")
	}
	if _, err := scratchDatabaseTarget(dbURL); err != nil {
		t.Fatalf("invalid MP880_TEST_DATABASE_URL: %v", err)
	}
	return dbURL
}

func openMP880Scratch(t *testing.T) (*pgxpool.Pool, *pgxpool.Pool, string) {
	t.Helper()
	mp880TestDatabaseURL(t)
	admin := openTestPool(t)
	ctx := context.Background()
	schema := createScratchSchema(t, ctx, admin, "mp880_test_")
	scoped := openTestPoolWithSearchPath(t, schema+", public")
	var current string
	if err := scoped.QueryRow(ctx, "SELECT current_schema()").Scan(&current); err != nil {
		t.Fatalf("read current_schema: %v", err)
	}
	if current != schema {
		t.Fatalf("current_schema = %q, want %q", current, schema)
	}
	return admin, scoped, schema
}

func realMigrationFilesForVersions(t *testing.T, direction string, versions ...string) []string {
	t.Helper()
	files, err := migrations.Files(direction)
	if err != nil {
		t.Fatalf("Files(%q): %v", direction, err)
	}
	want := make(map[string]bool, len(versions))
	for _, version := range versions {
		want[version] = true
	}
	var selected []string
	for _, file := range files {
		if want[migrations.ExtractVersion(file)] {
			selected = append(selected, file)
			delete(want, migrations.ExtractVersion(file))
		}
	}
	if len(want) != 0 {
		t.Fatalf("missing %q migration files: %v", direction, want)
	}
	return selected
}
