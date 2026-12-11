package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func categoryOf(err error) Category {
	c, _ := classify(err)
	return c
}

func TestFindBindingMatchesExactNameOnly(t *testing.T) {
	vcap := `{
	  "a": [{"name": "pg", "credentials": {"marker": "short"}}],
	  "b": [{"name": "pg-2", "credentials": {"marker": "suffix"}},
	        {"name": "PG-main", "credentials": {"marker": "case"}},
	        {"name": "pg-main", "credentials": {"marker": "exact"}}]
	}`
	creds, err := findBinding(vcap, "pg-main")
	if err != nil {
		t.Fatalf("Fehler: %v", err)
	}
	if creds["marker"] != "exact" {
		t.Fatalf("falsche Bindung: %v", creds)
	}
	if _, err := findBinding(vcap, "pg-mai"); categoryOf(err) != CatNotConfigured {
		t.Fatalf("Praefix darf nicht passen: %v", err)
	}
	if _, err := findBinding(vcap, " pg-main"); categoryOf(err) != CatNotConfigured {
		t.Fatalf("Name mit Leerzeichen darf nicht passen: %v", err)
	}
}

func TestFindBindingFailsClosedOnAmbiguity(t *testing.T) {
	cases := map[string]string{
		"same group":      `{"x": [{"name": "dup", "credentials": {}}, {"name": "dup", "credentials": {}}]}`,
		"different group": `{"x": [{"name": "dup", "credentials": {}}], "y": [{"name": "dup", "credentials": {}}]}`,
	}
	for name, vcap := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := findBinding(vcap, "dup"); categoryOf(err) != CatBindingAmbiguous {
				t.Fatalf("erwartet binding_ambiguous, bekam %v", err)
			}
		})
	}
}

func TestFindBindingNotConfigured(t *testing.T) {
	for name, c := range map[string]struct{ vcap, binding string }{
		"no binding name": {`{"x": [{"name": "a", "credentials": {}}]}`, ""},
		"no VCAP":         {"", "a"},
		"empty VCAP":      {"{}", "a"},
		"name absent":     {`{"x": [{"name": "b", "credentials": {}}]}`, "a"},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := findBinding(c.vcap, c.binding); categoryOf(err) != CatNotConfigured {
				t.Fatalf("erwartet not_configured, bekam %v", err)
			}
		})
	}
}

func TestFindBindingRejectsMalformedInput(t *testing.T) {
	for name, vcap := range map[string]string{
		"not json":               `{"x": [`,
		"top level array":        `[{"name": "a"}]`,
		"group not array":        `{"x": {"name": "a", "credentials": {}}}`,
		"credentials not object": `{"x": [{"name": "a", "credentials": ["secret"]}]}`,
		"credentials missing":    `{"x": [{"name": "a"}]}`,
		"name not string":        `{"x": [{"name": 7, "credentials": {}}]}`,
		"trailing garbage":       `{"x": [{"name": "a", "credentials": {}}]} {}`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := findBinding(vcap, "a"); categoryOf(err) != CatConfigInvalid {
				t.Fatalf("erwartet config_invalid, bekam %v", err)
			}
		})
	}
}

func TestCAOverride(t *testing.T) {
	ca := unrelatedCAPEM(t)
	dir := t.TempDir()
	file := filepath.Join(dir, "ca.pem")
	if err := os.WriteFile(file, []byte(ca), 0o600); err != nil {
		t.Fatal(err)
	}

	if pool, src, err := loadCAOverride(envMap(nil)); err != nil || pool != nil || src != "none" {
		t.Fatalf("ohne Override: %v %v %v", pool, src, err)
	}
	if pool, src, err := loadCAOverride(envMap(map[string]string{envCAPEM: ca})); err != nil || pool == nil || src != "env" {
		t.Fatalf("aus env: %v %v", src, err)
	}
	if pool, src, err := loadCAOverride(envMap(map[string]string{envCAFile: file})); err != nil || pool == nil || src != "file" {
		t.Fatalf("aus Datei: %v %v", src, err)
	}
	for name, env := range map[string]map[string]string{
		"both set":     {envCAPEM: ca, envCAFile: file},
		"garbage PEM":  {envCAPEM: "not a certificate"},
		"missing file": {envCAFile: filepath.Join(dir, "absent.pem")},
		"directory":    {envCAFile: dir},
	} {
		t.Run(name, func(t *testing.T) {
			if _, _, err := loadCAOverride(envMap(env)); categoryOf(err) != CatConfigInvalid {
				t.Fatalf("erwartet config_invalid, bekam %v", err)
			}
		})
	}
}

func TestBooleanFlagsAreStrict(t *testing.T) {
	for _, v := range []string{"yes", "1", "TRUE ", "on"} {
		if _, err := parseBool(envMap(map[string]string{envPGVector: v}), envPGVector); categoryOf(err) != CatConfigInvalid {
			t.Fatalf("%q muss abgelehnt werden", v)
		}
	}
	for v, want := range map[string]bool{"": false, "false": false, "true": true} {
		got, err := parseBool(envMap(map[string]string{envPGVector: v}), envPGVector)
		if err != nil || got != want {
			t.Fatalf("%q: %v %v", v, got, err)
		}
	}
}

// Keine Zugangsdaten, keine Ziele, keine Antwortinhalte und keine rohen
// Fehlertexte duerfen in Log, /status oder /readyz auftauchen.
func TestSecretsAreNeverDisclosed(t *testing.T) {
	const secret = "S3cr3t-Synthetic-Pa55"
	const user = "synthetic-user-xyz"
	const bodyMarker = "BODY-MARKER-SYNTHETIC"

	authSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"` + bodyMarker + ` ` + secret + `"}`))
	}))
	defer authSrv.Close()

	osCreds := func(uri string) map[string]any {
		return map[string]any{"uri": uri, "username": user, "password": secret}
	}

	cases := []struct {
		name    string
		service string
		env     map[string]string
		forbid  []string
	}{
		{
			name:    "opensearch malformed uri",
			service: "opensearch",
			env: map[string]string{
				"VCAP_SERVICES": vcapWith(t, "os", "b", map[string]any{"uri": "https://" + user + ":" + secret + "@%zz"}),
			},
		},
		{
			name:    "opensearch wrong CA",
			service: "opensearch",
			env: map[string]string{
				"VCAP_SERVICES": vcapWith(t, "os", "b", osCreds(authSrv.URL)),
				envCAPEM:        unrelatedCAPEM(t),
			},
			forbid: []string{authSrv.URL, strings.TrimPrefix(authSrv.URL, "https://"), "127.0.0.1"},
		},
		{
			name:    "opensearch 401 with body",
			service: "opensearch",
			env: map[string]string{
				"VCAP_SERVICES": vcapWith(t, "os", "b", osCreds(authSrv.URL)),
				envCAPEM:        certPEM(authSrv.Certificate()),
			},
			forbid: []string{authSrv.URL, strings.TrimPrefix(authSrv.URL, "https://"), "127.0.0.1", bodyMarker},
		},
		{
			name:    "postgres malformed port, insecure sslmode",
			service: "postgresql",
			env: map[string]string{
				"VCAP_SERVICES": vcapWith(t, "pg", "b", map[string]any{
					"uri": "postgres://" + user + ":" + secret + "@db.example.invalid:notaport/app?sslmode=disable",
				}),
			},
			forbid: []string{"db.example.invalid", "sslmode"},
		},
		{
			name:    "rabbitmq plain amqp refused",
			service: "rabbitmq",
			env: map[string]string{
				"VCAP_SERVICES": vcapWith(t, "rmq", "b", map[string]any{
					"host": "mq.example.invalid", "port": 5672, "username": user, "password": secret,
				}),
			},
			forbid: []string{"mq.example.invalid", "amqp://"},
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			c.env[envBinding] = "b"
			out := &syncBuffer{}
			check := buildCheck(c.service, envMap(c.env))
			r := NewRunner(c.service, check, time.Minute, 5*time.Second, out, time.Now)
			snap, _ := r.RunOnce(context.Background())
			if snap.State == StatePass {
				t.Fatal("darf nicht bestehen")
			}
			_, status := get(t, r.Handler(), http.MethodGet, "/status")
			_, ready := get(t, r.Handler(), http.MethodGet, "/readyz")
			_, err := check(context.Background())
			var errText string
			if err != nil {
				errText = err.Error()
			}
			all := out.String() + status + ready + errText + snap.Detail
			for _, f := range append([]string{secret, user, "postgres://", "https://"}, c.forbid...) {
				if strings.Contains(all, f) {
					t.Fatalf("Ausgabe enthaelt %q:\n%s", f, all)
				}
			}
		})
	}
}

func TestProbeErrorTextIsOnlyCategoryAndDetail(t *testing.T) {
	inner := errors.New("password=" + "S3cr3t")
	err := fail(CatAuth, "root:http_401", inner)
	if err.Error() != "auth: root:http_401" {
		t.Fatalf("Error() = %q", err.Error())
	}
	if !errors.Is(err, inner) {
		t.Fatal("Ursache muss fuer errors.Is erreichbar bleiben")
	}
}
