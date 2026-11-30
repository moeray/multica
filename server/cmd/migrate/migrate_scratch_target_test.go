package main

import (
	"errors"
	"net"
	"net/url"
	"os"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

type scratchTarget struct {
	Host        string
	Port        uint16
	Database    string
	RedactedDSN string
}

var mp880DSNUserInfo = regexp.MustCompile(`://[^/\s]+@`)

func redactMP880DSN(raw string) string {
	return mp880DSNUserInfo.ReplaceAllString(raw, "://***:***@")
}

func scratchDatabaseTarget(raw string) (scratchTarget, error) {
	if strings.TrimSpace(raw) == "" {
		return scratchTarget{}, errors.New("MP880_TEST_DATABASE_URL is empty")
	}
	for _, key := range []string{"PGOPTIONS", "PGSERVICE", "PGSERVICEFILE"} {
		if strings.TrimSpace(os.Getenv(key)) != "" {
			return scratchTarget{}, errors.New(key + " must be empty for a scratch target")
		}
	}
	u, err := url.Parse(raw)
	if err != nil {
		return scratchTarget{}, errors.New("parse scratch DSN: " + err.Error())
	}
	if u.Scheme != "postgres" && u.Scheme != "postgresql" {
		return scratchTarget{}, errors.New("scratch DSN must use postgres://")
	}
	if strings.Contains(u.Host, ",") {
		return scratchTarget{}, errors.New("scratch DSN must name exactly one host")
	}
	if u.User == nil {
		return scratchTarget{}, errors.New("scratch DSN must embed user:password")
	}
	user := u.User.Username()
	password, hasPassword := u.User.Password()
	if user == "" || !hasPassword || password == "" {
		return scratchTarget{}, errors.New("scratch DSN must embed user:password")
	}
	host := u.Hostname()
	if host == "" {
		return scratchTarget{}, errors.New("scratch DSN must name a host")
	}
	if ip := net.ParseIP(host); ip != nil {
		if !ip.IsLoopback() {
			return scratchTarget{}, errors.New("scratch DSN host must be loopback")
		}
	} else if !strings.EqualFold(host, "localhost") {
		return scratchTarget{}, errors.New("scratch DSN host must be loopback")
	}
	database := strings.TrimPrefix(u.Path, "/")
	if database == "" || (!strings.HasSuffix(database, "_mp880") && !strings.HasSuffix(database, "_mp880_replay")) {
		return scratchTarget{}, errors.New("scratch database must end with _mp880 or _mp880_replay")
	}
	sslmode := u.Query().Get("sslmode")
	if sslmode != "disable" && sslmode != "require" {
		return scratchTarget{}, errors.New("scratch DSN sslmode must be disable or require")
	}
	port := uint16(5432)
	if rawPort := u.Port(); rawPort != "" {
		parsed, err := strconv.ParseUint(rawPort, 10, 16)
		if err != nil || parsed == 0 {
			return scratchTarget{}, errors.New("scratch DSN port is invalid")
		}
		port = uint16(parsed)
	}
	return scratchTarget{
		Host:        host,
		Port:        port,
		Database:    database,
		RedactedDSN: redactMP880DSN(raw),
	}, nil
}

func TestScratchDatabaseTarget(t *testing.T) {
	for _, key := range []string{"PGOPTIONS", "PGSERVICE", "PGSERVICEFILE"} {
		t.Setenv(key, "")
	}
	cases := []struct {
		name    string
		dsn     string
		wantErr bool
	}{
		{name: "empty", dsn: "", wantErr: true},
		{name: "accept loopback ipv4", dsn: "postgres://user:pass@127.0.0.1:5432/foo_mp880?sslmode=disable"},
		{name: "accept localhost replay", dsn: "postgres://user:pass@localhost:5432/foo_mp880_replay?sslmode=require"},
		{name: "reject missing password", dsn: "postgres://user@localhost:5432/foo_mp880?sslmode=disable", wantErr: true},
		{name: "reject non-loopback", dsn: "postgres://user:pass@10.0.0.1:5432/foo_mp880?sslmode=disable", wantErr: true},
		{name: "reject database suffix", dsn: "postgres://user:pass@localhost:5432/foo?sslmode=disable", wantErr: true},
		{name: "reject prefer sslmode", dsn: "postgres://user:pass@localhost:5432/foo_mp880?sslmode=prefer", wantErr: true},
		{name: "reject multi host", dsn: "postgres://user:pass@localhost,127.0.0.1:5432/foo_mp880?sslmode=disable", wantErr: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			target, err := scratchDatabaseTarget(tc.dsn)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("scratchDatabaseTarget(%q) accepted, want error", tc.dsn)
				}
				return
			}
			if err != nil {
				t.Fatalf("scratchDatabaseTarget(%q): %v", tc.dsn, err)
			}
			if target.Host == "" || target.Port == 0 || target.Database == "" {
				t.Fatalf("incomplete target: %+v", target)
			}
			if strings.Contains(target.RedactedDSN, "pass") {
				t.Fatalf("redacted DSN still contains the password: %q", target.RedactedDSN)
			}
		})
	}

	t.Setenv("PGSERVICE", "not-empty")
	if _, err := scratchDatabaseTarget("postgres://user:pass@localhost:5432/foo_mp880?sslmode=disable"); err == nil {
		t.Fatal("non-empty PGSERVICE must be rejected")
	}

	redacted := redactMP880DSN("postgres://user:secret@localhost:5432/foo")
	if strings.Contains(redacted, "secret") || !strings.Contains(redacted, "***:***@") {
		t.Fatalf("redactMP880DSN = %q", redacted)
	}
}
