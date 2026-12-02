package main

import "testing"

func TestReviewDedupePredicateMatches(t *testing.T) {
	expected := "(dedupe_key IS NOT NULL) AND (status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text, 'waiting_local_directory'::text]))"
	tests := []struct {
		name     string
		actual   string
		expected string
		want     bool
	}{
		{name: "expected verbatim", actual: expected, expected: expected, want: true},
		{name: "postgres outer parentheses", actual: "(" + expected + ")", expected: expected, want: true},
		{name: "collapsed whitespace", actual: "  (dedupe_key   IS NOT NULL)   AND\n(status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text, 'waiting_local_directory'::text]))  ", expected: expected, want: true},
		{name: "postgres outer parentheses and whitespace", actual: " ( " + expected + " ) ", expected: expected, want: true},
		{name: "added status", actual: "(" + expected[:len(expected)-1] + ", 'done'::text]))", expected: expected, want: false},
		{name: "removed status", actual: "(dedupe_key IS NOT NULL) AND (status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text]))", expected: expected, want: false},
		{name: "changed cast", actual: "(" + expected[:len(expected)-1] + "::text]))", expected: expected, want: false},
		{name: "wrong key column", actual: "(other_key IS NOT NULL) AND (status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text, 'waiting_local_directory'::text]))", expected: expected, want: false},
		{name: "internal parentheses changed", actual: "((dedupe_key IS NOT NULL) AND (status = ANY (ARRAY['queued'::text, 'deferred'::text, 'dispatched'::text, 'running'::text, 'waiting_local_directory'::text]))) AND (true)", expected: expected, want: false},
		{name: "only outer parentheses with extra closing", actual: "((" + expected + ")", expected: expected, want: false},
		{name: "two outer parentheses", actual: "((" + expected + "))", expected: expected, want: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := reviewDedupePredicateMatches(tt.actual, tt.expected); got != tt.want {
				t.Fatalf("reviewDedupePredicateMatches() = %v, want %v\nactual=%q\nexpected=%q", got, tt.want, tt.actual, tt.expected)
			}
		})
	}
}

func TestStripBalancedOuterParentheses(t *testing.T) {
	tests := []struct {
		name   string
		value  string
		want   string
		wantOK bool
	}{
		{name: "single balanced wrapper", value: "(a AND (b))", want: "a AND (b)", wantOK: true},
		{name: "no wrapper", value: "a AND (b)", want: "", wantOK: false},
		{name: "unbalanced inner", value: "(a AND (b)", want: "", wantOK: false},
		{name: "closes before end", value: "(a) AND (b)", want: "", wantOK: false},
		{name: "multiple wrappers", value: "((a AND b))", want: "(a AND b)", wantOK: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, ok := stripBalancedOuterParentheses(tt.value)
			if got != tt.want || ok != tt.wantOK {
				t.Fatalf("stripBalancedOuterParentheses(%q) = (%q, %v), want (%q, %v)", tt.value, got, ok, tt.want, tt.wantOK)
			}
		})
	}
}
