package main

// PostgreSQL: echte Anmeldung, echtes SQL (SELECT 42), immer ueber TLS mit
// Pruefung von Kette und Hostnamen. Was die Bindung an sslmode oder anderen
// Parametern mitbringt, wird verworfen - eine URI darf die Probe nicht in den
// Klartext oder ohne Zertifikatspruefung schicken.

import (
	"context"
	"crypto/x509"
	"errors"
	"net"
	"net/url"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

// postgresConfig liest die Adresse aus `fqdn-uri`, sonst aus `uri`. fqdn-uri
// zuerst, weil `host`/kurze Namen aus dem CF-Container nicht aufloesbar sein
// koennen (FINDINGS #5). Ist fqdn-uri da, aber kaputt, gibt es keinen
// Rueckfall auf uri.
func postgresConfig(creds map[string]any, roots *x509.CertPool) (*pgx.ConnConfig, error) {
	raw, ok, err := credString(creds, "fqdn-uri")
	if err != nil {
		return nil, err
	}
	if !ok {
		if raw, ok, err = credString(creds, "uri"); err != nil {
			return nil, err
		}
	}
	if !ok {
		return nil, fail(CatConfigInvalid, "missing_field=uri", nil)
	}

	// Den url-Fehler NICHT weiterreichen: er enthaelt die URI samt Passwort.
	u, perr := url.Parse(raw)
	if perr != nil {
		return nil, fail(CatConfigInvalid, "malformed_uri", nil)
	}
	if u.Scheme != "postgres" && u.Scheme != "postgresql" {
		return nil, fail(CatConfigInvalid, "uri_scheme_not_postgres", nil)
	}
	host, port := u.Hostname(), u.Port()
	user := u.User.Username()
	pass, hasPass := u.User.Password()
	db := strings.TrimPrefix(u.Path, "/")
	switch {
	case host == "":
		return nil, fail(CatConfigInvalid, "missing_uri_part=host", nil)
	case !validPort(port):
		return nil, fail(CatConfigInvalid, "missing_uri_part=port", nil)
	case user == "":
		return nil, fail(CatConfigInvalid, "missing_uri_part=user", nil)
	case !hasPass:
		return nil, fail(CatConfigInvalid, "missing_uri_part=password", nil)
	case db == "" || strings.Contains(db, "/"):
		return nil, fail(CatConfigInvalid, "missing_uri_part=database", nil)
	}

	// Neu aufgebaut aus Host, Port, Benutzer, Passwort, Datenbank - ohne die
	// Query der Bindung (sslmode, host=, options=, ...).
	clean := url.URL{
		Scheme:   "postgres",
		User:     url.UserPassword(user, pass),
		Host:     net.JoinHostPort(host, port),
		Path:     "/" + db,
		RawQuery: "sslmode=verify-full",
	}
	cfg, perr := pgx.ParseConfig(clean.String())
	if perr != nil {
		return nil, fail(CatConfigInvalid, "postgres_config_rejected", nil)
	}
	// Ersetzen statt dem Parser zu vertrauen: unabhaengig von PG*-Variablen
	// oder Dateien unter ~/.postgresql gilt genau diese Pruefung, und ohne
	// Fallbacks gibt es keinen zweiten Versuch ohne TLS.
	cfg.TLSConfig = newTLSConfig(host, roots)
	cfg.Fallbacks = nil
	cfg.RuntimeParams["application_name"] = "service-live-probe"
	return cfg, nil
}

func pgErr(err error) error {
	var pe *pgconn.PgError
	if errors.As(err, &pe) && strings.HasPrefix(pe.Code, "28") { // invalid_authorization_specification, invalid_password
		return fail(CatAuth, "", err)
	}
	return sanitize(err) // pgconn-Fehler nennen Host/Benutzer im Text
}

func postgresCheck(cfg *pgx.ConnConfig, pgvector bool) CheckFunc {
	return func(ctx context.Context) (string, error) {
		conn, err := pgx.ConnectConfig(ctx, cfg)
		if err != nil {
			return "", pgErr(err)
		}
		defer func() {
			cctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			_ = conn.Close(cctx)
		}()

		var v int
		if err := conn.QueryRow(ctx, "SELECT 42").Scan(&v); err != nil {
			return "", pgErr(err)
		}
		if v != 42 {
			return "", fail(CatUnexpected, "select_42_mismatch", nil)
		}
		if !pgvector {
			return "select_42=ok", nil
		}

		// Nur lesend: Erweiterung vorhanden und eine Vektor-Distanz rechenbar.
		var installed bool
		if err := conn.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'vector')").Scan(&installed); err != nil {
			return "", pgErr(err)
		}
		if !installed {
			return "", fail(CatPGVector, "extension_not_installed", nil)
		}
		var d float64
		if err := conn.QueryRow(ctx, "SELECT '[1,2,3]'::vector <-> '[1,2,5]'::vector").Scan(&d); err != nil {
			return "", fail(CatPGVector, "vector_query_failed", err)
		}
		if d != 2 {
			return "", fail(CatPGVector, "vector_distance_mismatch", nil)
		}
		return "select_42=ok pgvector=ok", nil
	}
}
