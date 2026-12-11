package main

import (
	"context"
	"testing"
)

// Diese Tests oeffnen keine Verbindung. Sie pruefen, dass die Verbindungs-
// konfiguration TLS mit Zertifikatspruefung erzwingt, gleich was in der URI
// oder in PG*-Umgebungsvariablen steht.

func TestPostgresConfigForcesVerifiedTLS(t *testing.T) {
	t.Setenv("PGSSLMODE", "disable")
	ca := poolFromPEM(t, unrelatedCAPEM(t))

	for _, mode := range []string{"disable", "allow", "prefer", "require", "verify-ca"} {
		t.Run(mode, func(t *testing.T) {
			cfg, err := postgresConfig(map[string]any{
				"uri": "postgresql://u:p@db.example.invalid:5432/app?sslmode=" + mode + "&host=other.example.invalid",
			}, ca)
			if err != nil {
				t.Fatalf("Fehler: %v", err)
			}
			if cfg.TLSConfig == nil || cfg.TLSConfig.InsecureSkipVerify {
				t.Fatal("TLS nicht erzwungen oder Pruefung abgeschaltet")
			}
			if cfg.TLSConfig.ServerName != "db.example.invalid" {
				t.Fatalf("ServerName = %q", cfg.TLSConfig.ServerName)
			}
			if cfg.TLSConfig.RootCAs != ca {
				t.Fatal("CA-Override nicht verwendet")
			}
			if len(cfg.Fallbacks) != 0 {
				t.Fatalf("%d Fallbacks - ein Klartext-Rueckfall waere moeglich", len(cfg.Fallbacks))
			}
			if cfg.Host != "db.example.invalid" || cfg.Port != 5432 || cfg.Database != "app" || cfg.User != "u" {
				t.Fatalf("Ziel veraendert: %s:%d/%s", cfg.Host, cfg.Port, cfg.Database)
			}
		})
	}
}

func TestPostgresConfigPrefersFQDNURI(t *testing.T) {
	cfg, err := postgresConfig(map[string]any{
		"uri":      "postgresql://u:p@short-name:5432/app",
		"fqdn-uri": "postgresql://u:p@long.name.example.invalid:5432/app",
		"host":     "ignored.example.invalid",
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Host != "long.name.example.invalid" || cfg.TLSConfig.RootCAs != nil {
		t.Fatalf("Host = %q", cfg.Host)
	}
}

func TestPostgresConfigRejectsIncompleteOrForeignURIs(t *testing.T) {
	for name, uri := range map[string]any{
		"wrong scheme":     "mysql://u:p@db.example.invalid:3306/app",
		"missing port":     "postgresql://u:p@db.example.invalid/app",
		"missing password": "postgresql://u@db.example.invalid:5432/app",
		"missing database": "postgresql://u:p@db.example.invalid:5432/",
		"missing host":     "postgresql://u:p@:5432/app",
		"port zero":        "postgresql://u:p@db.example.invalid:0/app",
		"not a string":     42,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := postgresConfig(map[string]any{"uri": uri}, nil); categoryOf(err) != CatConfigInvalid {
				t.Fatalf("erwartet config_invalid, bekam %v", err)
			}
		})
	}
	if _, err := postgresConfig(map[string]any{"host": "db.example.invalid", "port": 5432}, nil); categoryOf(err) != CatConfigInvalid {
		t.Fatalf("host/port allein darf nicht genuegen: %v", err)
	}
	// fqdn-uri vorhanden, aber kaputt: kein stiller Rueckfall auf uri.
	if _, err := postgresConfig(map[string]any{
		"fqdn-uri": "postgresql://u:p@db.example.invalid:x/app",
		"uri":      "postgresql://u:p@db.example.invalid:5432/app",
	}, nil); categoryOf(err) != CatConfigInvalid {
		t.Fatalf("kaputte fqdn-uri muss scheitern: %v", err)
	}
}

func TestPostgresPGVectorFlagIsStrict(t *testing.T) {
	env := envMap(map[string]string{
		"VCAP_SERVICES": vcapWith(t, "pg", "b", map[string]any{"uri": "postgresql://u:p@db.example.invalid:5432/app"}),
		envBinding:      "b",
		envPGVector:     "yes",
	})
	if _, err := buildCheck("postgresql", env)(context.Background()); categoryOf(err) != CatConfigInvalid {
		t.Fatalf("erwartet config_invalid, bekam %v", err)
	}
}
