package main

// Konfiguration: Umgebungsvariablen und genau EINE Bindung aus VCAP_SERVICES.
// Alles, was nicht eindeutig ist, scheitert - geraten wird nichts.

import (
	"bytes"
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strconv"
	"time"
)

const (
	envService    = "PROBE_SERVICE"
	envBinding    = "PROBE_BINDING_NAME"
	envInterval   = "PROBE_INTERVAL"
	envTimeout    = "PROBE_TIMEOUT"
	envCAPEM      = "PROBE_CA_CERT_PEM"
	envCAFile     = "PROBE_CA_CERT_FILE"
	envPGVector   = "PROBE_PGVECTOR"
	envAMQPPlain  = "PROBE_RABBITMQ_ALLOW_PLAINTEXT"
	envOSYellow   = "PROBE_OPENSEARCH_ACCEPT_YELLOW"
	envVCAP       = "VCAP_SERVICES"
	maxCAFileSize = 1 << 20
)

const (
	defaultInterval = 60 * time.Second
	minInterval     = 15 * time.Second
	maxInterval     = time.Hour
	defaultTimeout  = 10 * time.Second
	minTimeout      = time.Second
	maxTimeout      = 30 * time.Second
)

var services = map[string]bool{"postgresql": true, "rabbitmq": true, "opensearch": true}

// parseTiming liest Intervall und Frist. Unlesbare Werte sind ein Fehler;
// lesbare, aber unsichere Werte werden in die Grenzen gezogen und gemeldet.
// Die Frist ist hoechstens das halbe Intervall.
func parseTiming(getenv func(string) string) (interval, timeout time.Duration, notes []string, err error) {
	parse := func(key string, def time.Duration) (time.Duration, error) {
		v := getenv(key)
		if v == "" {
			return def, nil
		}
		d, err := time.ParseDuration(v)
		if err != nil || d <= 0 {
			return 0, errors.New(key + " ist keine positive Go-Dauer (z.B. 60s)")
		}
		return d, nil
	}
	if interval, err = parse(envInterval, defaultInterval); err != nil {
		return 0, 0, nil, err
	}
	if timeout, err = parse(envTimeout, defaultTimeout); err != nil {
		return 0, 0, nil, err
	}
	clamp := func(d, lo, hi time.Duration, name string) time.Duration {
		switch {
		case d < lo:
			notes = append(notes, name+"_raised_to_minimum")
			return lo
		case d > hi:
			notes = append(notes, name+"_lowered_to_maximum")
			return hi
		}
		return d
	}
	interval = clamp(interval, minInterval, maxInterval, "interval")
	timeout = clamp(timeout, minTimeout, maxTimeout, "timeout")
	if timeout > interval/2 {
		timeout = interval / 2
		notes = append(notes, "timeout_lowered_to_half_interval")
	}
	return interval, timeout, notes, nil
}

// parseBool akzeptiert nur "", "false" und "true". Alles andere ist ein
// Konfigurationsfehler - ein Tippfehler darf kein Verhalten still aendern.
func parseBool(getenv func(string) string, key string) (bool, error) {
	switch getenv(key) {
	case "", "false":
		return false, nil
	case "true":
		return true, nil
	}
	return false, fail(CatConfigInvalid, "invalid_bool="+key, nil)
}

// findBinding sucht in allen Gruppen von VCAP_SERVICES die Bindung, deren
// `name` exakt PROBE_BINDING_NAME ist. Keine -> NOT_CONFIGURED, mehrere ->
// binding_ambiguous. Es gibt keinen Rueckfall auf Label, Tags oder "die
// einzige vorhandene Bindung".
func findBinding(vcap, name string) (map[string]any, error) {
	if name == "" {
		return nil, fail(CatNotConfigured, "binding_name_unset", nil)
	}
	if vcap == "" {
		return nil, fail(CatNotConfigured, "vcap_services_unset", nil)
	}
	// Bindungen als Map mit exakten Schluesseln: ein Struct wuerde "Name"
	// oder "NAME" ebenfalls als `name` nehmen (der letzte gewinnt).
	var groups map[string][]map[string]json.RawMessage
	dec := json.NewDecoder(bytes.NewReader([]byte(vcap)))
	if err := dec.Decode(&groups); err != nil {
		return nil, fail(CatConfigInvalid, "vcap_services_malformed", nil)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fail(CatConfigInvalid, "vcap_services_malformed", nil)
	}
	// encoding/json nimmt bei doppelten Schluesseln still den letzten Wert.
	// Doppelte Gruppen, Namen oder Credentials waeren damit mehrdeutig.
	if dup, err := hasDuplicateKeys([]byte(vcap)); err != nil {
		return nil, fail(CatConfigInvalid, "vcap_services_malformed", nil)
	} else if dup {
		return nil, fail(CatConfigInvalid, "vcap_services_duplicate_key", nil)
	}

	var found []json.RawMessage
	for _, bindings := range groups {
		for _, b := range bindings {
			var bname string
			if raw, ok := b["name"]; ok {
				if err := json.Unmarshal(raw, &bname); err != nil {
					return nil, fail(CatConfigInvalid, "vcap_services_malformed", nil)
				}
			}
			if bname == name {
				found = append(found, b["credentials"])
			}
		}
	}
	switch len(found) {
	case 0:
		return nil, fail(CatNotConfigured, "binding_not_found", nil)
	case 1:
	default:
		return nil, fail(CatBindingAmbiguous, "binding_name_not_unique", nil)
	}

	var creds map[string]any
	d := json.NewDecoder(bytes.NewReader(found[0]))
	d.UseNumber()
	if len(found[0]) == 0 || d.Decode(&creds) != nil || creds == nil {
		return nil, fail(CatConfigInvalid, "credentials_not_object", nil)
	}
	return creds, nil
}

// hasDuplicateKeys laeuft Token fuer Token durch den JSON-Text und meldet, ob
// irgendein Objekt - auf jeder Tiefe, auch in Arrays - einen Schluessel
// zweimal enthaelt. Verglichen werden die dekodierten Schluessel, also wie
// encoding/json sie zuordnen wuerde ("name" == "name"). Kein Rekursions-
// abstieg, nur ein Stapel; der Text ist vom Aufrufer bereits als genau ein
// gueltiger JSON-Wert geprueft. Schluessel oder Werte gelangen nie in einen
// Fehlertext.
func hasDuplicateKeys(data []byte) (bool, error) {
	type frame struct {
		keys    map[string]struct{} // nil: Array
		wantKey bool
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var stack []*frame
	valueDone := func() {
		if n := len(stack); n > 0 && stack[n-1].keys != nil {
			stack[n-1].wantKey = true
		}
	}
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			if len(stack) != 0 {
				return false, errors.New("unexpected end")
			}
			return false, nil
		}
		if err != nil {
			return false, errors.New("malformed")
		}
		if n := len(stack); n > 0 && stack[n-1].wantKey {
			if tok == json.Delim('}') {
				stack = stack[:n-1]
				valueDone()
				continue
			}
			k, ok := tok.(string)
			if !ok {
				return false, errors.New("malformed")
			}
			if _, dup := stack[n-1].keys[k]; dup {
				return true, nil
			}
			stack[n-1].keys[k] = struct{}{}
			stack[n-1].wantKey = false
			continue
		}
		switch tok {
		case json.Delim('{'):
			stack = append(stack, &frame{keys: map[string]struct{}{}, wantKey: true})
		case json.Delim('['):
			stack = append(stack, &frame{})
		case json.Delim(']'), json.Delim('}'):
			if len(stack) == 0 {
				return false, errors.New("malformed")
			}
			stack = stack[:len(stack)-1]
			valueDone()
		default:
			valueDone()
		}
	}
}

// credString liest ein Feld als Text. Zahlen sind erlaubt (Ports kommen mal
// als Zahl, mal als Text - siehe db-probe), alles andere nicht.
func credString(creds map[string]any, key string) (string, bool, error) {
	v, ok := creds[key]
	if !ok || v == nil {
		return "", false, nil
	}
	switch t := v.(type) {
	case string:
		return t, t != "", nil
	case json.Number:
		return t.String(), true, nil
	}
	return "", false, fail(CatConfigInvalid, "field_type="+key, nil)
}

func validPort(p string) bool {
	n, err := strconv.Atoi(p)
	return err == nil && n > 0 && n <= 65535
}

// loadCAOverride: optionaler, ausdruecklich vertrauter CA-Satz - entweder als
// PEM in PROBE_CA_CERT_PEM oder als Datei in PROBE_CA_CERT_FILE (z.B. mit
// gepusht oder eingehaengt). Beides zugleich ist mehrdeutig und scheitert.
// Gesetzt ersetzt er den System-Trust; nicht gesetzt gilt der System-Trust.
func loadCAOverride(getenv func(string) string) (*x509.CertPool, string, error) {
	pemText, file := getenv(envCAPEM), getenv(envCAFile)
	var data []byte
	var source string
	switch {
	case pemText != "" && file != "":
		return nil, "", fail(CatConfigInvalid, "ca_override_ambiguous", nil)
	case pemText != "":
		data, source = []byte(pemText), "env"
	case file != "":
		f, err := os.Open(file)
		if err != nil {
			return nil, "", fail(CatConfigInvalid, "ca_file_unreadable", nil)
		}
		defer f.Close()
		data, err = io.ReadAll(io.LimitReader(f, maxCAFileSize))
		if err != nil {
			return nil, "", fail(CatConfigInvalid, "ca_file_unreadable", nil)
		}
		source = "file"
	default:
		return nil, "none", nil
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(data) {
		return nil, "", fail(CatConfigInvalid, "ca_override_no_certificates", nil)
	}
	return pool, source, nil
}

// buildCheck wertet die Konfiguration EINMAL beim Start aus. Ist sie
// unbrauchbar, liefert jede periodische Pruefung denselben Fehler - die App
// bleibt am Leben und meldet ihn sichtbar, statt im Startabbruch zu enden.
func buildCheck(service string, getenv func(string) string) CheckFunc {
	static := func(err error) CheckFunc {
		return func(context.Context) (string, error) { return "", err }
	}
	creds, err := findBinding(getenv(envVCAP), getenv(envBinding))
	if err != nil {
		return static(err)
	}
	roots, _, err := loadCAOverride(getenv)
	if err != nil {
		return static(err)
	}

	switch service {
	case "postgresql":
		pgvector, err := parseBool(getenv, envPGVector)
		if err != nil {
			return static(err)
		}
		cfg, err := postgresConfig(creds, roots)
		if err != nil {
			return static(err)
		}
		return postgresCheck(cfg, pgvector)
	case "rabbitmq":
		allowPlain, err := parseBool(getenv, envAMQPPlain)
		if err != nil {
			return static(err)
		}
		t, err := amqpTargetFrom(creds, allowPlain)
		if err != nil {
			return static(err)
		}
		return rabbitCheck(t, roots)
	case "opensearch":
		acceptYellow, err := parseBool(getenv, envOSYellow)
		if err != nil {
			return static(err)
		}
		t, err := opensearchTargetFrom(creds)
		if err != nil {
			return static(err)
		}
		return opensearchCheck(t, roots, acceptYellow)
	}
	return static(fail(CatConfigInvalid, "unknown_service", nil))
}
