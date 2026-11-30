package main

import (
	"slices"
	"sort"
	"testing"

	"github.com/multica-ai/multica/server/internal/migrations"
)

func TestMigrationNeedsRun(t *testing.T) {
	cases := []struct {
		name      string
		direction string
		recorded  bool
		want      bool
	}{
		{name: "up pending", direction: "up", recorded: false, want: true},
		{name: "up recorded", direction: "up", recorded: true, want: false},
		{name: "down recorded", direction: "down", recorded: true, want: true},
		{name: "down unrecorded", direction: "down", recorded: false, want: false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := migrationNeedsRun(tc.direction, tc.recorded); got != tc.want {
				t.Fatalf("migrationNeedsRun(%q, %v) = %v, want %v", tc.direction, tc.recorded, got, tc.want)
			}
		})
	}
}

func TestDownLedgerTraversalSemantics(t *testing.T) {
	upVersions, err := migrations.AllVersions()
	if err != nil {
		t.Fatalf("AllVersions: %v", err)
	}
	downFiles, err := migrations.Files("down")
	if err != nil {
		t.Fatalf("Files(down): %v", err)
	}
	downVersions := make([]string, len(downFiles))
	for i, file := range downFiles {
		downVersions[i] = migrations.ExtractVersion(file)
	}
	if len(upVersions) != 803 || len(downVersions) != 803 {
		t.Fatalf("version counts = up:%d down:%d, want 803/803", len(upVersions), len(downVersions))
	}

	upSorted := slices.Clone(upVersions)
	downSorted := slices.Clone(downVersions)
	sort.Strings(upSorted)
	sort.Strings(downSorted)
	if !slices.Equal(upSorted, downSorted) {
		t.Fatal("up and down version sets differ")
	}
	for i := 1; i < len(upVersions); i++ {
		if upVersions[i-1] >= upVersions[i] {
			t.Fatalf("up versions not strictly ascending at %d: %q >= %q", i, upVersions[i-1], upVersions[i])
		}
	}
	for i := 1; i < len(downVersions); i++ {
		if downVersions[i-1] <= downVersions[i] {
			t.Fatalf("down versions not strictly descending at %d: %q <= %q", i, downVersions[i-1], downVersions[i])
		}
	}

	recorded := make(map[string]bool, len(downVersions)-1)
	for i, version := range downVersions {
		if i == len(downVersions)-1 {
			continue
		}
		recorded[version] = true
	}
	traverse, selected, skipped := 0, 0, 0
	for _, version := range downVersions {
		traverse++
		if migrationNeedsRun("down", recorded[version]) {
			selected++
		} else {
			skipped++
		}
	}
	if traverse != 803 || selected != 802 || skipped != 1 {
		t.Fatalf("down traversal = traverse:%d selected:%d skipped:%d, want 803/802/1", traverse, selected, skipped)
	}
}

func TestDownTraversalSkipsUnrecorded(t *testing.T) {
	files := []string{
		"003_third.down.sql",
		"002_second.down.sql",
		"001_first.down.sql",
	}
	recorded := map[string]bool{
		"003_third":  true,
		"002_second": true,
	}
	var selected, skipped []string
	for _, file := range files {
		version := migrations.ExtractVersion(file)
		if migrationNeedsRun("down", recorded[version]) {
			selected = append(selected, version)
		} else {
			skipped = append(skipped, version)
		}
	}
	if !slices.Equal(selected, []string{"003_third", "002_second"}) {
		t.Fatalf("selected = %v, want [003_third 002_second]", selected)
	}
	if !slices.Equal(skipped, []string{"001_first"}) {
		t.Fatalf("skipped = %v, want [001_first]", skipped)
	}
}
