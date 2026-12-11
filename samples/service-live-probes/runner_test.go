package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func passCheck(context.Context) (string, error) { return "synthetic=ok", nil }

func failCheck(context.Context) (string, error) {
	return "", fail(CatUnexpected, "synthetic_failure", nil)
}

func get(t *testing.T, h http.Handler, method, path string) (int, string) {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(method, path, nil))
	return rec.Code, rec.Body.String()
}

func statusOf(t *testing.T, h http.Handler) map[string]any {
	t.Helper()
	code, body := get(t, h, http.MethodGet, "/status")
	if code != http.StatusOK {
		t.Fatalf("/status = %d, erwartet 200", code)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(body), &m); err != nil {
		t.Fatalf("/status kein JSON: %v", err)
	}
	return m
}

func TestHealthzIsProcessLivenessOnly(t *testing.T) {
	r := NewRunner("opensearch", failCheck, time.Minute, time.Second, &syncBuffer{}, newFakeClock().Now)
	h := r.Handler()

	if code, _ := get(t, h, http.MethodGet, "/healthz"); code != http.StatusOK {
		t.Fatalf("/healthz vor erster Pruefung = %d, erwartet 200", code)
	}
	r.RunOnce(context.Background())
	if code, _ := get(t, h, http.MethodGet, "/healthz"); code != http.StatusOK {
		t.Fatalf("/healthz nach fehlgeschlagener Pruefung = %d, erwartet 200", code)
	}
}

func TestReadyzFollowsRecentPassingCheck(t *testing.T) {
	clock := newFakeClock()
	var failing atomic.Bool
	check := func(ctx context.Context) (string, error) {
		if failing.Load() {
			return failCheck(ctx)
		}
		return passCheck(ctx)
	}
	r := NewRunner("postgresql", check, time.Minute, 5*time.Second, &syncBuffer{}, clock.Now)
	h := r.Handler()

	// Vor der ersten Pruefung: nicht bereit, Zustand PENDING.
	if code, _ := get(t, h, http.MethodGet, "/readyz"); code != http.StatusServiceUnavailable {
		t.Fatalf("/readyz vor erster Pruefung = %d, erwartet 503", code)
	}
	if s := statusOf(t, h); s["state"] != "PENDING" || s["ready"] != false {
		t.Fatalf("Status vor erster Pruefung: %v", s)
	}

	// Bestanden: bereit.
	r.RunOnce(context.Background())
	if code, _ := get(t, h, http.MethodGet, "/readyz"); code != http.StatusOK {
		t.Fatalf("/readyz nach bestandener Pruefung = %d, erwartet 200", code)
	}

	// Veraltet: das letzte PASS ist zu alt, also nicht mehr bereit.
	clock.Advance(r.StaleAfter() + time.Second)
	if code, _ := get(t, h, http.MethodGet, "/readyz"); code != http.StatusServiceUnavailable {
		t.Fatalf("/readyz mit veraltetem PASS = %d, erwartet 503", code)
	}
	if s := statusOf(t, h); s["state"] != "PASS" || s["ready"] != false {
		t.Fatalf("veralteter Status: %v", s)
	}

	// Frisch bestanden, dann fehlgeschlagen: die letzte Pruefung zaehlt.
	r.RunOnce(context.Background())
	if code, _ := get(t, h, http.MethodGet, "/readyz"); code != http.StatusOK {
		t.Fatalf("/readyz nach erneutem PASS = %d", code)
	}
	passedAt := clock.Now()
	clock.Advance(time.Minute)
	failing.Store(true)
	r.RunOnce(context.Background())
	if code, _ := get(t, h, http.MethodGet, "/readyz"); code != http.StatusServiceUnavailable {
		t.Fatalf("/readyz nach FAIL = %d, erwartet 503", code)
	}

	s := statusOf(t, h)
	if s["state"] != "FAIL" || s["category"] != string(CatUnexpected) || s["detail"] != "synthetic_failure" {
		t.Fatalf("Status nach FAIL: %v", s)
	}
	if s["last_success_at"] != passedAt.UTC().Format(time.RFC3339Nano) {
		t.Fatalf("last_success_at = %v, erwartet %v", s["last_success_at"], passedAt)
	}
	if s["checked_at"] != clock.Now().UTC().Format(time.RFC3339Nano) {
		t.Fatalf("checked_at = %v", s["checked_at"])
	}
	if s["consecutive_failures"] != float64(1) || s["checks_total"] != float64(3) {
		t.Fatalf("Zaehler: %v", s)
	}
	if _, ok := s["duration_ms"]; !ok {
		t.Fatal("duration_ms fehlt")
	}
}

func TestNotConfiguredIsVisibleAndNeverAPass(t *testing.T) {
	out := &syncBuffer{}
	check := func(context.Context) (string, error) {
		return "", fail(CatNotConfigured, "binding_not_found", nil)
	}
	r := NewRunner("opensearch", check, time.Minute, time.Second, out, newFakeClock().Now)
	snap, _ := r.RunOnce(context.Background())

	if snap.State != StateNotConfigured {
		t.Fatalf("Zustand = %s, erwartet %s", snap.State, StateNotConfigured)
	}
	if code, _ := get(t, r.Handler(), http.MethodGet, "/readyz"); code != http.StatusServiceUnavailable {
		t.Fatalf("/readyz = %d, erwartet 503", code)
	}
	if !strings.Contains(out.String(), "PROBE NOT_CONFIGURED ") {
		t.Fatalf("Log zeigt NOT_CONFIGURED nicht: %q", out.String())
	}
}

func TestNoWriteOrTriggerEndpoints(t *testing.T) {
	var calls atomic.Int32
	check := func(context.Context) (string, error) { calls.Add(1); return "", nil }
	r := NewRunner("rabbitmq", check, time.Minute, time.Second, &syncBuffer{}, newFakeClock().Now)
	h := r.Handler()

	for _, path := range []string{"/healthz", "/readyz", "/status"} {
		for _, m := range []string{http.MethodPost, http.MethodPut, http.MethodDelete, http.MethodPatch} {
			if code, _ := get(t, h, m, path); code != http.StatusMethodNotAllowed {
				t.Errorf("%s %s = %d, erwartet 405", m, path, code)
			}
		}
	}
	for _, path := range []string{"/", "/check", "/run", "/trigger", "/status/run"} {
		if code, _ := get(t, h, http.MethodGet, path); code != http.StatusNotFound {
			t.Errorf("GET %s = %d, erwartet 404", path, code)
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("HTTP-Aufrufe haben %d Pruefungen ausgeloest", calls.Load())
	}
}

func TestCheckTimeoutIsBoundedAndChecksNeverOverlap(t *testing.T) {
	release := make(chan struct{})
	var calls, running, maxRunning atomic.Int32
	// Diese Pruefung ignoriert ihren Kontext absichtlich: auch eine
	// fehlerhafte Pruefung darf weder blockieren noch sich ueberlappen.
	check := func(context.Context) (string, error) {
		calls.Add(1)
		n := running.Add(1)
		for {
			m := maxRunning.Load()
			if n <= m || maxRunning.CompareAndSwap(m, n) {
				break
			}
		}
		<-release
		running.Add(-1)
		return "", nil
	}
	r := NewRunner("rabbitmq", check, time.Minute, 50*time.Millisecond, &syncBuffer{}, newFakeClock().Now)

	start := time.Now()
	snap, ran := r.RunOnce(context.Background())
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("Pruefung nicht begrenzt: %v", elapsed)
	}
	if !ran || snap.State != StateFail || snap.Category != CatTimeout {
		t.Fatalf("erwartet FAIL/timeout, bekam ran=%v %s/%s", ran, snap.State, snap.Category)
	}

	// Die alte Pruefung laeuft noch: die naechste wird uebersprungen.
	snap, ran = r.RunOnce(context.Background())
	if ran || calls.Load() != 1 || snap.SkippedOverlaps != 1 {
		t.Fatalf("Ueberlappung nicht verhindert: ran=%v calls=%d skipped=%d", ran, calls.Load(), snap.SkippedOverlaps)
	}

	close(release)
	deadline := time.Now().Add(2 * time.Second)
	for {
		snap, ran = r.RunOnce(context.Background())
		if ran {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("Pruefung nach Freigabe nicht wieder lauffaehig")
		}
		time.Sleep(5 * time.Millisecond)
	}
	if snap.State != StatePass {
		t.Fatalf("erwartet PASS nach Freigabe, bekam %s/%s", snap.State, snap.Category)
	}
	if maxRunning.Load() != 1 {
		t.Fatalf("gleichzeitig laufende Pruefungen: %d", maxRunning.Load())
	}
}

func TestPanicInCheckIsContained(t *testing.T) {
	check := func(context.Context) (string, error) { panic("synthetic") }
	r := NewRunner("postgresql", check, time.Minute, time.Second, &syncBuffer{}, newFakeClock().Now)
	snap, _ := r.RunOnce(context.Background())
	if snap.State != StateFail || snap.Category != CatInternal {
		t.Fatalf("erwartet FAIL/internal, bekam %s/%s", snap.State, snap.Category)
	}
}

func TestLogLinesAreStructured(t *testing.T) {
	out := &syncBuffer{}
	var failing atomic.Bool
	check := func(ctx context.Context) (string, error) {
		if failing.Load() {
			return "", errors.New("raw driver text that must not be logged")
		}
		return passCheck(ctx)
	}
	r := NewRunner("postgresql", check, time.Minute, time.Second, out, newFakeClock().Now)
	r.RunOnce(context.Background())
	failing.Store(true)
	r.RunOnce(context.Background())

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 2 {
		t.Fatalf("erwartet 2 Zeilen, bekam %q", lines)
	}
	for i, want := range []string{"PASS", "FAIL"} {
		prefix := "PROBE " + want + " "
		if !strings.HasPrefix(lines[i], prefix) {
			t.Fatalf("Zeile %d: %q", i, lines[i])
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(strings.TrimPrefix(lines[i], prefix)), &m); err != nil {
			t.Fatalf("Zeile %d kein JSON: %v", i, err)
		}
		if m["service"] != "postgresql" || m["outcome"] != want {
			t.Fatalf("Zeile %d: %v", i, m)
		}
		for _, k := range []string{"category", "duration_ms", "time", "check"} {
			if _, ok := m[k]; !ok {
				t.Fatalf("Zeile %d ohne %q: %v", i, k, m)
			}
		}
	}
	if strings.Contains(out.String(), "raw driver text") {
		t.Fatal("rohe Fehlermeldung im Log")
	}
}

func TestParseTiming(t *testing.T) {
	cases := []struct {
		name                     string
		env                      map[string]string
		wantInterval, wantTimout time.Duration
		wantErr                  bool
	}{
		{"defaults", nil, 60 * time.Second, 10 * time.Second, false},
		{"explicit", map[string]string{envInterval: "120s", envTimeout: "20s"}, 120 * time.Second, 20 * time.Second, false},
		{"interval below minimum is raised", map[string]string{envInterval: "1s"}, minInterval, minInterval / 2, false},
		{"timeout above maximum is lowered", map[string]string{envInterval: "10m", envTimeout: "5m"}, 10 * time.Minute, maxTimeout, false},
		{"timeout below minimum is raised", map[string]string{envTimeout: "1ms"}, 60 * time.Second, minTimeout, false},
		{"timeout never exceeds half the interval", map[string]string{envInterval: "20s", envTimeout: "30s"}, 20 * time.Second, 10 * time.Second, false},
		{"garbage interval", map[string]string{envInterval: "sixty"}, 0, 0, true},
		{"garbage timeout", map[string]string{envTimeout: "-"}, 0, 0, true},
		{"negative interval", map[string]string{envInterval: "-60s"}, 0, 0, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			iv, to, _, err := parseTiming(envMap(c.env))
			if c.wantErr {
				if err == nil {
					t.Fatal("Fehler erwartet")
				}
				return
			}
			if err != nil || iv != c.wantInterval || to != c.wantTimout {
				t.Fatalf("bekam %v/%v/%v", iv, to, err)
			}
		})
	}
}

func TestOnceModeExitCodes(t *testing.T) {
	out := &syncBuffer{}
	env := envMap(map[string]string{envService: "opensearch"}) // keine Bindung
	if code := run([]string{"-once"}, env, out); code == 0 {
		t.Fatal("-once ohne Bindung muss ungleich 0 enden")
	}
	if !strings.Contains(out.String(), "PROBE NOT_CONFIGURED ") {
		t.Fatalf("NOT_CONFIGURED nicht sichtbar: %q", out.String())
	}

	if code := run([]string{"-once"}, envMap(map[string]string{envService: "mysql"}), &syncBuffer{}); code == 0 {
		t.Fatal("unbekannter PROBE_SERVICE muss ungleich 0 enden")
	}
	if code := run([]string{"-once"}, envMap(nil), &syncBuffer{}); code == 0 {
		t.Fatal("fehlender PROBE_SERVICE muss ungleich 0 enden")
	}
}
