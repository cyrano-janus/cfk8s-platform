package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func bindungFuer(uri, user, pass string) bindung {
	var b bindung
	b.Name = "os"
	b.Credentials.URI, b.Credentials.Username, b.Credentials.Password = uri, user, pass
	return b
}

func TestAnmeldung(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if u, p, ok := r.BasicAuth(); !ok || u != "admin" || p != "geheim" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "https://")

	fall := []struct {
		name, uri, user, pass string
		zert                  string
		status                int
	}{
		{"Felder", "https://" + host, "admin", "geheim", "unbekannte-ca", 200},
		{"nur uri", "https://admin:geheim@" + host, "", "", "unbekannte-ca", 200},
		{"falsches Passwort", "https://" + host, "admin", "falsch", "unbekannte-ca", 401},
	}
	for _, f := range fall {
		a := anmeldung(bindungFuer(f.uri, f.user, f.pass))
		if a == nil || a.Zertifikat != f.zert || a.Status != f.status {
			t.Errorf("%s: got %+v, want zertifikat=%s status=%d", f.name, a, f.zert, f.status)
			continue
		}
		roh, _ := json.Marshal(a)
		if strings.Contains(string(roh), "geheim") || strings.Contains(string(roh), host) {
			t.Errorf("%s: Befund enthaelt Zugangsdaten oder Adresse: %s", f.name, roh)
		}
	}
}

func TestAnmeldung_NurFuerHTTPS(t *testing.T) {
	for _, uri := range []string{"", "postgresql://u:p@db:5432/x", "http://h:80"} {
		if a := anmeldung(bindungFuer(uri, "u", "p")); a != nil {
			t.Errorf("%q: erwartet keine Anmeldeprobe, got %+v", uri, a)
		}
	}
}

func TestAnmeldung_GesperrterWegOhneAdresseImFehler(t *testing.T) {
	// 192.0.2.0/24 ist TEST-NET-1: nicht geroutet, die Verbindung laeuft in die Frist.
	a := anmeldung(bindungFuer("https://u:geheim@192.0.2.1:9200", "", ""))
	if a == nil || a.Zertifikat != "fehler" || a.Fehler == "" || strings.Contains(a.Fehler, "192.0.2.1") {
		t.Errorf("got %+v", a)
	}
}
