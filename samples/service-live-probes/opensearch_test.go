package main

import (
	"context"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	osUser = "synthetic-os-user"
	osPass = "synthetic-os-pass"
)

// fakeOpenSearch ist ein lokaler HTTPS-Server, der nur die beiden
// Lesezugriffe der Probe kennt und jede Anfrage protokolliert.
type fakeOpenSearch struct {
	*httptest.Server
	mu       sync.Mutex
	requests []string
}

func newFakeOpenSearch(t *testing.T, health string, override http.HandlerFunc) *fakeOpenSearch {
	t.Helper()
	f := &fakeOpenSearch{}
	f.Server = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.requests = append(f.requests, r.Method+" "+r.URL.Path)
		f.mu.Unlock()
		if override != nil {
			override(w, r)
			return
		}
		u, p, ok := r.BasicAuth()
		if !ok || u != osUser || p != osPass {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/":
			_, _ = w.Write([]byte(`{"name":"n","version":{"number":"0.0.0-synthetic"}}`))
		case "/_cluster/health":
			_, _ = w.Write([]byte(`{"cluster_name":"c","status":"` + health + `"}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	// Erwartete TLS-Abbrueche (fremde CA) nicht als Rauschen ausgeben.
	f.Config.ErrorLog = log.New(io.Discard, "", 0)
	f.StartTLS()
	t.Cleanup(f.Close)
	return f
}

func (f *fakeOpenSearch) seen() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.requests...)
}

func osEnv(t *testing.T, creds map[string]any, extra map[string]string) func(string) string {
	env := map[string]string{
		"VCAP_SERVICES": vcapWith(t, "opensearch", "os-binding", creds),
		envBinding:      "os-binding",
	}
	for k, v := range extra {
		env[k] = v
	}
	return envMap(env)
}

func runOS(t *testing.T, env func(string) string) Snapshot {
	t.Helper()
	r := NewRunner("opensearch", buildCheck("opensearch", env), time.Minute, 5*time.Second, &syncBuffer{}, time.Now)
	snap, _ := r.RunOnce(context.Background())
	return snap
}

func TestOpenSearchPassesWithTrustedCAAndOnlyReads(t *testing.T) {
	f := newFakeOpenSearch(t, "green", nil)
	snap := runOS(t, osEnv(t,
		map[string]any{"uri": f.URL, "username": osUser, "password": osPass},
		map[string]string{envCAPEM: certPEM(f.Certificate())}))

	if snap.State != StatePass || snap.Detail != "cluster_status=green" {
		t.Fatalf("erwartet PASS/green, bekam %s/%s/%s", snap.State, snap.Category, snap.Detail)
	}
	want := []string{"GET /", "GET /_cluster/health"}
	if got := f.seen(); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("Anfragen = %v, erwartet %v", got, want)
	}
}

func TestOpenSearchClusterStatusPolicy(t *testing.T) {
	cases := []struct {
		health       string
		acceptYellow string
		wantState    string
		wantCategory Category
	}{
		{"green", "", StatePass, CatOK},
		{"yellow", "", StateFail, CatClusterUnhealthy},
		{"yellow", "true", StatePass, CatOK},
		{"red", "true", StateFail, CatClusterUnhealthy},
		{"purple", "true", StateFail, CatUnexpected},
	}
	for _, c := range cases {
		t.Run(c.health+"/"+c.acceptYellow, func(t *testing.T) {
			f := newFakeOpenSearch(t, c.health, nil)
			snap := runOS(t, osEnv(t,
				map[string]any{"uri": f.URL, "username": osUser, "password": osPass},
				map[string]string{envCAPEM: certPEM(f.Certificate()), envOSYellow: c.acceptYellow}))
			if snap.State != c.wantState || snap.Category != c.wantCategory {
				t.Fatalf("bekam %s/%s/%s", snap.State, snap.Category, snap.Detail)
			}
		})
	}
}

func TestOpenSearchRejectsWrongCA(t *testing.T) {
	f := newFakeOpenSearch(t, "green", nil)
	creds := map[string]any{"uri": f.URL, "username": osUser, "password": osPass}

	// Fremde CA als Override.
	snap := runOS(t, osEnv(t, creds, map[string]string{envCAPEM: unrelatedCAPEM(t)}))
	if snap.State != StateFail || snap.Category != CatTLS {
		t.Fatalf("fremde CA: %s/%s", snap.State, snap.Category)
	}
	// Ohne Override: System-Trust kennt die Test-CA nicht.
	snap = runOS(t, osEnv(t, creds, nil))
	if snap.State != StateFail || snap.Category != CatTLS {
		t.Fatalf("System-Trust: %s/%s", snap.State, snap.Category)
	}
	if n := len(f.seen()); n != 0 {
		t.Fatalf("Server hat trotz TLS-Fehler %d Anfragen gesehen", n)
	}
}

func TestOpenSearchAuthAndHTTPFailures(t *testing.T) {
	f := newFakeOpenSearch(t, "green", nil)
	ca := map[string]string{envCAPEM: certPEM(f.Certificate())}

	snap := runOS(t, osEnv(t, map[string]any{"uri": f.URL, "username": osUser, "password": "wrong"}, ca))
	if snap.Category != CatAuth || snap.Detail != "root:http_401" {
		t.Fatalf("falsches Passwort: %s/%s", snap.Category, snap.Detail)
	}

	redirect := newFakeOpenSearch(t, "green", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "https://elsewhere.example.invalid/", http.StatusFound)
	})
	snap = runOS(t, osEnv(t, map[string]any{"uri": redirect.URL, "username": osUser, "password": osPass},
		map[string]string{envCAPEM: certPEM(redirect.Certificate())}))
	if snap.Category != CatUnexpected || snap.Detail != "root:redirect_not_followed" {
		t.Fatalf("Redirect: %s/%s", snap.Category, snap.Detail)
	}
	if n := len(redirect.seen()); n != 1 {
		t.Fatalf("Redirect wurde verfolgt: %d Anfragen", n)
	}
}

func TestOpenSearchBindingRules(t *testing.T) {
	cases := map[string]map[string]any{
		"plain http":                 {"uri": "http://os.example.invalid:9200", "username": "u", "password": "p"},
		"missing uri":                {"username": "u", "password": "p"},
		"missing password":           {"uri": "https://os.example.invalid:9200", "username": "u"},
		"userinfo and fields":        {"uri": "https://a:b@os.example.invalid:9200", "username": "u", "password": "p"},
		"userinfo, anderes Passwort": {"uri": "https://u:x@os.example.invalid:9200", "username": "u", "password": "p"},
		"userinfo und nur ein Feld":  {"uri": "https://u:p@os.example.invalid:9200", "username": "u"},
		"uri not a string":           {"uri": 9200, "username": "u", "password": "p"},
		"no host":                    {"uri": "https:///path", "username": "u", "password": "p"},
	}
	for name, creds := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := opensearchTargetFrom(creds); categoryOf(err) != CatConfigInvalid {
				t.Fatalf("erwartet config_invalid, bekam %v", err)
			}
		})
	}

	// So bindet der Broker OpenSearch: Felder UND dieselben Werte in der uri.
	if tg, err := opensearchTargetFrom(map[string]any{"uri": "https://u:p@os.example.invalid:9200", "username": "u", "password": "p"}); err != nil || tg.user != "u" || tg.pass != "p" || tg.base.User != nil {
		t.Fatalf("uebereinstimmende Felder und userinfo sind eindeutig: %+v, %v", tg, err)
	}

	tg, err := opensearchTargetFrom(map[string]any{"uri": "https://a:b@os.example.invalid:9200/prefix/?x=1#f"})
	if err != nil {
		t.Fatalf("userinfo allein ist erlaubt: %v", err)
	}
	if tg.user != "a" || tg.pass != "b" || tg.base.User != nil || tg.base.RawQuery != "" || tg.base.Fragment != "" {
		t.Fatalf("Ziel nicht bereinigt: %+v", tg.base)
	}
}

func TestOpenSearchMissingBindingIsNotConfigured(t *testing.T) {
	snap := runOS(t, envMap(map[string]string{envBinding: "os-binding"}))
	if snap.State != StateNotConfigured {
		t.Fatalf("erwartet NOT_CONFIGURED, bekam %s/%s", snap.State, snap.Category)
	}
}

func TestOnceModeAgainstLocalOpenSearch(t *testing.T) {
	f := newFakeOpenSearch(t, "green", nil)
	creds := map[string]any{"uri": f.URL, "username": osUser, "password": osPass}
	base := map[string]string{
		envService:      "opensearch",
		envBinding:      "os-binding",
		"VCAP_SERVICES": vcapWith(t, "opensearch", "os-binding", creds),
	}

	good := map[string]string{envCAPEM: certPEM(f.Certificate())}
	bad := map[string]string{envCAPEM: unrelatedCAPEM(t)}
	for k, v := range base {
		good[k], bad[k] = v, v
	}
	if code := run([]string{"-once"}, envMap(good), &syncBuffer{}); code != 0 {
		t.Fatalf("-once mit gueltiger CA = %d, erwartet 0", code)
	}
	out := &syncBuffer{}
	if code := run([]string{"-once"}, envMap(bad), out); code == 0 {
		t.Fatal("-once mit fremder CA muss ungleich 0 enden")
	}
	if !strings.Contains(out.String(), "PROBE FAIL ") || !strings.Contains(out.String(), `"category":"tls"`) {
		t.Fatalf("Log: %q", out.String())
	}
}
