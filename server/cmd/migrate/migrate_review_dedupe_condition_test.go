package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/multica-ai/multica/server/internal/migrations"
)

func TestReviewDedupeReplayConditionMatrix(t *testing.T) {
	v1States := []string{"absent", "usable", "invalid"}
	v2States := []string{"absent", "usable", "invalid"}
	counts := map[string]int{"v2": 0, "fail_closed": 0, "legacy": 0, "apply": 0}
	total := 0

	for _, legacy := range []bool{false, true} {
		for _, v1State := range v1States {
			for _, v2State := range v2States {
				for _, reviewKey := range []bool{false, true} {
					total++
					st := reviewDedupeReplayState{
						Legacy600: legacy,
						V1Usable:  v1State == "usable",
						V2Usable:  v2State == "usable",
						ReviewKey: reviewKey,
					}
					apply, reason, err := reviewDedupeBackfillPlan(st)
					switch {
					case st.V2Usable:
						counts["v2"]++
						if apply || err != nil || reason != "v2 index already usable" {
							t.Fatalf("v2-usable state %+v: apply=%v reason=%q err=%v", st, apply, reason, err)
						}
					case st.ReviewKey:
						counts["fail_closed"]++
						if apply || err == nil || !strings.Contains(err.Error(), "reconcile") {
							t.Fatalf("fail-closed state %+v: apply=%v reason=%q err=%v", st, apply, reason, err)
						}
					case st.Legacy600 && st.V1Usable:
						counts["legacy"]++
						if apply || err != nil || reason != "legacy 600 backfill and v1 index already applied" {
							t.Fatalf("legacy state %+v: apply=%v reason=%q err=%v", st, apply, reason, err)
						}
					default:
						counts["apply"]++
						if !apply || err != nil || reason != "" {
							t.Fatalf("apply state %+v: apply=%v reason=%q err=%v", st, apply, reason, err)
						}
					}
				}
			}
		}
	}

	if total != 36 {
		t.Fatalf("matrix size = %d, want 36", total)
	}
	want := map[string]int{"v2": 12, "fail_closed": 12, "legacy": 2, "apply": 10}
	for category, count := range want {
		if counts[category] != count {
			t.Fatalf("%s count = %d, want %d (all=%v)", category, counts[category], count, counts)
		}
	}
}

func TestReviewDedupeDownIsForwardOnly(t *testing.T) {
	dir, err := migrations.ResolveDir()
	if err != nil {
		t.Fatalf("ResolveDir: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "781_review_task_deferred_retry_cleanup.down.sql"))
	if err != nil {
		t.Fatalf("read 781 down: %v", err)
	}
	var sqlLines []string
	for _, line := range strings.Split(string(raw), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "--") {
			continue
		}
		sqlLines = append(sqlLines, trimmed)
	}
	if len(sqlLines) != 0 {
		t.Fatalf("781 down must be comment-only, got %q", strings.Join(sqlLines, " "))
	}

	condition, ok := downMigrationConditions["781_review_task_deferred_retry_cleanup"]
	if !ok {
		t.Fatal("781 down condition is not registered")
	}
	apply, reason, err := condition(context.Background(), nil)
	if err != nil {
		t.Fatalf("781 down condition: %v", err)
	}
	if apply || !strings.Contains(reason, "forward-only") {
		t.Fatalf("781 down condition = apply:%v reason:%q, want skip with forward-only", apply, reason)
	}
}
