package main

// Regressionstests zu den Review-Befunden: Kommandozeile, spaetes PASS,
// harter Abbruch bei RabbitMQ, doppelte JSON-Schluessel, Veraltung.
// Alles synthetisch und lokal (127.0.0.1), keine externen Systeme.

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// ---------------------------------------------------------------- main.go

// Unbekannte Flags, ungueltige Werte und Positionsargumente duerfen nie im
// Klartext ausgegeben werden - sie koennten Zugangsdaten enthalten.
func TestCommandLineIsNeverEchoed(t *testing.T) {
	const marker = "S3cr3t-Arg-Marker"
	env := envMap(map[string]string{envService: "opensearch"})
	// Jeder Fall mit Positionsargument steht hinter -once, damit selbst ein
	// fehlerhaftes Programm keinen HTTP-Server startet.
	cases := map[string]struct {
		args   []string
		detail string
	}{
		"unknown flag":             {[]string{"-" + marker}, "invalid_arguments"},
		"unknown flag with value":  {[]string{"--" + marker + "=x"}, "invalid_arguments"},
		"value names the secret":   {[]string{"-token=" + marker}, "invalid_arguments"},
		"invalid bool value":       {[]string{"-once=" + marker}, "invalid_arguments"},
		"unknown flag after once":  {[]string{"-once", "-" + marker}, "invalid_arguments"},
		"positional after flag":    {[]string{"-once", marker}, "unexpected_arguments"},
		"positional after --":      {[]string{"-once", "--", marker}, "unexpected_arguments"},
		"positional then flag":     {[]string{"-once", marker, "-x"}, "unexpected_arguments"},
		"empty positional":         {[]string{"-once", ""}, "unexpected_arguments"},
		"newline in unknown flag":  {[]string{"-a\nPROBE PASS " + marker}, "invalid_arguments"},
		"newline in invalid value": {[]string{"-once=\nPROBE PASS " + marker}, "invalid_arguments"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			out := &syncBuffer{}
			if code := run(c.args, env, out); code != 2 {
				t.Fatalf("Exit = %d, erwartet 2", code)
			}
			s := out.String()
			if strings.Contains(s, marker) {
				t.Fatalf("Argument im Klartext ausgegeben: %q", s)
			}
			lines := strings.Split(strings.TrimSuffix(s, "\n"), "\n")
			if len(lines) != 1 || !strings.HasPrefix(lines[0], "PROBE FATAL ") {
				t.Fatalf("erwartet genau eine PROBE FATAL-Zeile, bekam %q", s)
			}
			var m map[string]string
			if err := json.Unmarshal([]byte(strings.TrimPrefix(lines[0], "PROBE FATAL ")), &m); err != nil {
				t.Fatalf("kein JSON: %v", err)
			}
			if m["category"] != string(CatConfigInvalid) || m["detail"] != c.detail {
				t.Fatalf("Zeile: %v", m)
			}
		})
	}
}

// Hilfe bleibt moeglich, aber mit festem Text - auch wenn der Hilfe-Aufruf
// selbst einen Wert traegt.
func TestHelpIsFixedText(t *testing.T) {
	env := envMap(map[string]string{envService: "opensearch"})
	for _, args := range [][]string{{"-h"}, {"-help"}, {"--help"}, {"-h=S3cr3t-Arg-Marker"}, {"-once", "-h"}} {
		out := &syncBuffer{}
		if code := run(args, env, out); code != 0 {
			t.Fatalf("%q: Exit = %d, erwartet 0", args, code)
		}
		if out.String() != usageText {
			t.Fatalf("%q: Ausgabe %q, erwartet festen Hilfetext", args, out.String())
		}
	}
}

// parseArgs ist die Allowlist VOR jedem Parser: bekannt sind nur -once
// (optional mit Bool-Wert), Hilfe und ein abschliessendes "--". Alles andere
// endet mit einem festen Detail; die Eingabe selbst wird nie zurueckgegeben.
func TestParseArgsAllowlist(t *testing.T) {
	const marker = "S3cr3t-Arg-Marker"
	for _, c := range []struct {
		args   []string
		once   bool
		help   bool
		detail string
	}{
		{nil, false, false, ""},
		{[]string{"-once"}, true, false, ""},
		{[]string{"--once"}, true, false, ""},
		{[]string{"-once=true"}, true, false, ""},
		{[]string{"-once=false"}, false, false, ""},
		{[]string{"-once=1"}, true, false, ""},
		{[]string{"-once", "-once=false"}, false, false, ""},
		{[]string{"-once", "--"}, true, false, ""},
		{[]string{"--"}, false, false, ""},
		{[]string{"-h"}, false, true, ""},
		{[]string{"--help"}, false, true, ""},
		{[]string{"-help=" + marker}, false, true, ""},
		{[]string{"-once", "-h", marker}, true, true, ""},
		{[]string{"-" + marker}, false, false, "invalid_arguments"},
		{[]string{"--" + marker + "=x"}, false, false, "invalid_arguments"},
		{[]string{"-once=" + marker}, false, false, "invalid_arguments"},
		{[]string{"-once="}, false, false, "invalid_arguments"},
		{[]string{"---once"}, false, false, "invalid_arguments"},
		{[]string{"-=once"}, false, false, "invalid_arguments"},
		{[]string{"-" + marker, "-h"}, false, false, "invalid_arguments"},
		{[]string{marker}, false, false, "unexpected_arguments"},
		{[]string{"-"}, false, false, "unexpected_arguments"},
		{[]string{""}, false, false, "unexpected_arguments"},
		{[]string{"--", marker}, false, false, "unexpected_arguments"},
		{[]string{"-once", marker, "-h"}, false, false, "unexpected_arguments"},
	} {
		once, help, detail := parseArgs(c.args)
		if detail != "" {
			once = false // bei Fehlern ist once bedeutungslos
		}
		if once != c.once || help != c.help || detail != c.detail {
			t.Errorf("%q: once=%v help=%v detail=%q, erwartet %v/%v/%q", c.args, once, help, detail, c.once, c.help, c.detail)
		}
		if strings.Contains(detail, marker) {
			t.Errorf("%q: Detail enthaelt Eingabe", c.args)
		}
	}
}

// -------------------------------------------------------------- runner.go

// Kommt das Ergebnis gleichzeitig mit dem Fristablauf an, darf select den
// Erfolg waehlen - verbucht werden darf er trotzdem nicht. Der Test-Hook
// haelt den Runner genau zwischen Empfang und Verbuchung fest, bis die Frist
// sicher abgelaufen ist; das macht den Wettlauf deterministisch.
func TestSuccessReceivedAfterDeadlineIsNeverPass(t *testing.T) {
	out := &syncBuffer{}
	r := NewRunner("postgresql", passCheck, time.Minute, 20*time.Millisecond, out, newFakeClock().Now)
	var hooked atomic.Bool
	r.afterReceive = func(ctx context.Context) {
		hooked.Store(true)
		<-ctx.Done()
	}
	snap, ran := r.RunOnce(context.Background())
	if !hooked.Load() {
		t.Fatal("Hook nicht aufgerufen")
	}
	if !ran || snap.State != StateFail || snap.Category != CatTimeout || snap.Detail != "" {
		t.Fatalf("erwartet FAIL/timeout, bekam ran=%v %s/%s/%q", ran, snap.State, snap.Category, snap.Detail)
	}
	if !snap.LastSuccessAt.IsZero() || snap.ConsecutiveFailures != 1 {
		t.Fatalf("spaetes Ergebnis als Erfolg gezaehlt: %+v", snap)
	}
	if code, _ := get(t, r.Handler(), http.MethodGet, "/readyz"); code != http.StatusServiceUnavailable {
		t.Fatalf("/readyz = %d, erwartet 503", code)
	}
	if strings.Contains(out.String(), "PROBE PASS") || !strings.Contains(out.String(), "PROBE FAIL ") {
		t.Fatalf("Log: %q", out.String())
	}
}

// Dasselbe bei Abbruch des Elternkontexts (z.B. SIGTERM) statt Fristablauf.
func TestSuccessReceivedAfterCancellationIsNeverPass(t *testing.T) {
	parent, cancel := context.WithCancel(context.Background())
	defer cancel()
	r := NewRunner("rabbitmq", passCheck, time.Minute, time.Second, &syncBuffer{}, newFakeClock().Now)
	r.afterReceive = func(context.Context) { cancel() }
	snap, _ := r.RunOnce(parent)
	if snap.State != StateFail || snap.Category != CatTimeout || !snap.LastSuccessAt.IsZero() {
		t.Fatalf("erwartet FAIL/timeout ohne Erfolg, bekam %+v", snap)
	}
}

// Ein Fehler, der nach Fristablauf ankommt, wird als timeout verbucht, nicht
// mit seiner eigenen Kategorie (bisheriges Verhalten, bleibt erhalten).
func TestFailureReceivedAfterDeadlineIsTimeout(t *testing.T) {
	r := NewRunner("postgresql", failCheck, time.Minute, 20*time.Millisecond, &syncBuffer{}, newFakeClock().Now)
	r.afterReceive = func(ctx context.Context) { <-ctx.Done() }
	if snap, _ := r.RunOnce(context.Background()); snap.State != StateFail || snap.Category != CatTimeout {
		t.Fatalf("erwartet FAIL/timeout, bekam %s/%s", snap.State, snap.Category)
	}
}

// Die Entscheidung selbst, ohne Zeitabhaengigkeit: auch wenn der Kontext
// (noch) nicht abgelaufen meldet, zaehlt die monoton gemessene Dauer.
func TestCheckWasLate(t *testing.T) {
	const timeout = time.Second
	for _, c := range []struct {
		name    string
		ctxErr  error
		elapsed time.Duration
		want    bool
	}{
		{"fast", nil, 0, false},
		{"just in time", nil, timeout - time.Nanosecond, false},
		{"exactly at deadline", nil, timeout, true},
		{"after deadline, context not yet marked", nil, timeout + time.Millisecond, true},
		{"deadline exceeded", context.DeadlineExceeded, 0, true},
		{"cancelled", context.Canceled, 0, true},
		{"wrapped cancellation", errors.Join(errors.New("x"), context.Canceled), 0, true},
	} {
		if got := checkWasLate(c.ctxErr, c.elapsed, timeout); got != c.want {
			t.Errorf("%s: %v, erwartet %v", c.name, got, c.want)
		}
	}
}

// Ein zurueckgestellter Takt (negatives Alter) macht nicht bereit; die Grenze
// StaleAfter selbst gilt noch als frisch, eine Nanosekunde mehr nicht.
func TestReadinessRejectsNegativeAndStaleAge(t *testing.T) {
	clock := newFakeClock()
	r := NewRunner("opensearch", passCheck, time.Minute, 5*time.Second, &syncBuffer{}, clock.Now)
	h := r.Handler()
	r.RunOnce(context.Background())

	expect := func(step string, want int) {
		t.Helper()
		if code, _ := get(t, h, http.MethodGet, "/readyz"); code != want {
			t.Fatalf("%s: /readyz = %d, erwartet %d", step, code, want)
		}
		if s := statusOf(t, h); s["ready"] != (want == http.StatusOK) {
			t.Fatalf("%s: /status ready = %v", step, s["ready"])
		}
	}
	expect("frisch", http.StatusOK)
	clock.Advance(-time.Second)
	expect("Uhr zurueckgestellt", http.StatusServiceUnavailable)
	clock.Advance(-time.Hour)
	expect("Uhr weit zurueckgestellt", http.StatusServiceUnavailable)
	clock.Advance(time.Hour + time.Second)
	expect("Alter 0", http.StatusOK)
	clock.Advance(r.StaleAfter())
	expect("genau an der Grenze", http.StatusOK)
	clock.Advance(time.Nanosecond)
	expect("veraltet", http.StatusServiceUnavailable)
}

// Mit der echten Uhr behaelt der Zeitpunkt der Pruefung seine monotone
// Ablesung - Spruenge der Wanduhr verschieben das Alter dann nicht. Nach
// aussen (JSON) erscheint weiter nur UTC.
func TestCheckTimeKeepsMonotonicReading(t *testing.T) {
	r := NewRunner("opensearch", passCheck, time.Minute, 5*time.Second, &syncBuffer{}, time.Now)
	snap, _ := r.RunOnce(context.Background())
	if !strings.Contains(snap.checkedMono.String(), " m=") {
		t.Fatalf("keine monotone Ablesung: %s", snap.checkedMono)
	}
	if snap.CheckedAt.Location() != time.UTC {
		t.Fatalf("CheckedAt nicht UTC: %s", snap.CheckedAt)
	}
	if !r.ready(snap) {
		t.Fatal("frisches PASS nicht bereit")
	}
}

// ------------------------------------------------------------ rabbitmq.go

type blockingCloseConn struct {
	net.Conn
	entered chan struct{}
	release chan struct{}
	once    sync.Once
	closes  atomic.Int32
}

func (c *blockingCloseConn) Close() error {
	c.closes.Add(1)
	c.once.Do(func() { close(c.entered) })
	<-c.release
	return nil
}

type countingConn struct {
	net.Conn
	closes atomic.Int32
}

func (c *countingConn) Close() error { c.closes.Add(1); return nil }

// Ein haengendes Close darf den Abbruchpfad nicht blockieren: die Sperre ist
// waehrend Close nicht gehalten, und es wird genau einmal geschlossen.
func TestHardCloserDoesNotCloseUnderLock(t *testing.T) {
	bc := &blockingCloseConn{entered: make(chan struct{}), release: make(chan struct{})}
	var h hardCloser
	if !h.set(bc) {
		t.Fatal("set vor close muss gelingen")
	}
	closed := make(chan struct{})
	go func() { h.close(); close(closed) }()
	select {
	case <-bc.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("Close nicht aufgerufen")
	}

	other := &countingConn{}
	res := make(chan bool, 1)
	go func() { res <- h.set(other) }()
	select {
	case ok := <-res:
		if ok {
			t.Fatal("set nach close darf nicht gelingen")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Sperre waehrend Close gehalten")
	}
	second := make(chan struct{})
	go func() { h.close(); close(second) }()
	select {
	case <-second:
	case <-time.After(2 * time.Second):
		t.Fatal("zweites close blockiert")
	}

	close(bc.release)
	<-closed
	if n := bc.closes.Load(); n != 1 {
		t.Fatalf("Close %d-mal aufgerufen, erwartet 1", n)
	}
	if other.closes.Load() != 0 {
		t.Fatal("abgelehnte Verbindung vom Closer geschlossen - das ist Sache des Aufrufers")
	}
}

// tlsTestListener: lokaler TLS-Server, der den Handshake abschliesst und dann
// nur liest, nie antwortet - AMQP bleibt also im Verbindungsaufbau haengen.
type tlsTestListener struct {
	addr      string
	cert      *httptest.Server
	handshake chan struct{}
	peerGone  chan struct{}
}

func newStallingTLSListener(t *testing.T) *tlsTestListener {
	t.Helper()
	certSrv := httptest.NewUnstartedServer(http.NotFoundHandler())
	certSrv.StartTLS()
	cfg := certSrv.TLS.Clone()
	cfg.NextProtos = nil
	certSrv.Close() // nur fuer das Zertifikat gebraucht

	ln, err := tls.Listen("tcp", "127.0.0.1:0", cfg)
	if err != nil {
		t.Fatal(err)
	}
	l := &tlsTestListener{
		addr:      ln.Addr().String(),
		cert:      certSrv,
		handshake: make(chan struct{}),
		peerGone:  make(chan struct{}),
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		if err := c.(*tls.Conn).Handshake(); err != nil {
			return
		}
		close(l.handshake)
		_, _ = io.Copy(io.Discard, c) // endet, wenn der Client die Verbindung schliesst
		close(l.peerGone)
	}()
	t.Cleanup(func() { ln.Close(); wg.Wait() })
	return l
}

// Fuer TLS wird die darunterliegende TCP-Verbindung getrennt zurueckgegeben,
// damit der harte Abbruch sie direkt schliessen kann; im Klartext ist es
// dieselbe Verbindung.
func TestDialAMQPReturnsRawTCPConn(t *testing.T) {
	l := newStallingTLSListener(t)
	host, port, _ := net.SplitHostPort(l.addr)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	conn, raw, err := dialAMQP(ctx, amqpTarget{host: host, port: port, useTLS: true}, poolFromPEM(t, certPEM(l.cert.Certificate())))
	if err != nil {
		t.Fatalf("TLS-Dial: %v", err)
	}
	if _, ok := conn.(*tls.Conn); !ok {
		t.Fatalf("conn ist %T, erwartet *tls.Conn", conn)
	}
	if _, ok := raw.(*net.TCPConn); !ok {
		t.Fatalf("raw ist %T, erwartet *net.TCPConn", raw)
	}
	raw.Close()
	select {
	case <-l.peerGone:
	case <-time.After(3 * time.Second):
		t.Fatal("Schliessen der rohen Verbindung kam beim Server nicht an")
	}

	plain, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer plain.Close()
	go func() {
		if c, err := plain.Accept(); err == nil {
			c.Close()
		}
	}()
	host, port, _ = net.SplitHostPort(plain.Addr().String())
	conn, raw, err = dialAMQP(ctx, amqpTarget{host: host, port: port}, nil)
	if err != nil {
		t.Fatalf("Klartext-Dial: %v", err)
	}
	defer conn.Close()
	if conn != raw {
		t.Fatal("im Klartext muessen conn und raw dieselbe Verbindung sein")
	}
}

// Abbruch ohne Frist (nur cancel): kein Deadline-Mechanismus hilft, nur das
// harte Schliessen der TCP-Verbindung loest den haengenden AMQP-Aufbau.
func TestRabbitCheckCancellationHardClosesStalledTLS(t *testing.T) {
	l := newStallingTLSListener(t)
	tg, err := amqpTargetFrom(map[string]any{"uri": "amqps://u:p@" + l.addr + "/"}, false)
	if err != nil {
		t.Fatal(err)
	}
	check := rabbitCheck(tg, poolFromPEM(t, certPEM(l.cert.Certificate())))

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	type result struct {
		detail string
		err    error
	}
	done := make(chan result, 1)
	go func() {
		d, err := check(ctx)
		done <- result{d, err}
	}()

	select {
	case <-l.handshake:
	case res := <-done:
		t.Fatalf("Pruefung endete vor dem Abbruch: %q %v", res.detail, res.err)
	case <-time.After(5 * time.Second):
		t.Fatal("TLS-Handshake kam nicht zustande")
	}
	cancel()

	select {
	case res := <-done:
		if res.err == nil || res.detail != "" {
			t.Fatalf("abgebrochene Pruefung darf nicht bestehen: %q %v", res.detail, res.err)
		}
		if c := categoryOf(res.err); c != CatTimeout {
			t.Fatalf("erwartet timeout, bekam %s", c)
		}
		if strings.Contains(res.err.Error(), "127.0.0.1") {
			t.Fatalf("Fehlertext nennt das Ziel: %q", res.err.Error())
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Abbruch hat die haengende Pruefung nicht beendet")
	}
	select {
	case <-l.peerGone:
	case <-time.After(3 * time.Second):
		t.Fatal("Verbindung nach Abbruch nicht geschlossen")
	}
}

// ------------------------------------------------------------- config.go

// Doppelte Schluessel sind mehrdeutig (welcher Wert gilt?) und werden an
// jeder Stelle abgelehnt - ohne Schluessel oder Werte im Fehlertext.
func TestFindBindingRejectsDuplicateKeys(t *testing.T) {
	const marker = "Dup-Secret-Marker"
	for name, vcap := range map[string]string{
		"duplicate group":                `{"x": [{"name": "a", "credentials": {}}], "x": [{"name": "b", "credentials": {}}]}`,
		"duplicate group, same binding":  `{"x": [{"name": "a", "credentials": {}}], "x": [{"name": "a", "credentials": {}}]}`,
		"duplicate name":                 `{"x": [{"name": "zz", "name": "a", "credentials": {}}]}`,
		"duplicate name reversed":        `{"x": [{"name": "a", "name": "zz", "credentials": {}}]}`,
		"duplicate credentials":          `{"x": [{"name": "a", "credentials": {"password": "one"}, "credentials": {"password": "` + marker + `"}}]}`,
		"duplicate credential field":     `{"x": [{"name": "a", "credentials": {"password": "one", "password": "` + marker + `"}}]}`,
		"nested duplicate":               `{"x": [{"name": "a", "credentials": {"tls": {"ca": "1", "ca": "` + marker + `"}}}]}`,
		"duplicate inside array":         `{"x": [{"name": "a", "credentials": {"hosts": [{"h": "1", "h": "` + marker + `"}]}}]}`,
		"escaped duplicate":              `{"x": [{"name": "a", "name": "zz", "credentials": {}}]}`,
		"duplicate in unrelated binding": `{"x": [{"name": "a", "credentials": {}}], "y": [{"name": "o", "credentials": {"` + marker + `": 1, "` + marker + `": 2}}]}`,
		"duplicate empty key":            `{"x": [{"name": "a", "credentials": {"": 1, "": 2}}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			_, err := findBinding(vcap, "a")
			cat, detail := classify(err)
			if cat != CatConfigInvalid || detail != "vcap_services_duplicate_key" {
				t.Fatalf("erwartet config_invalid/vcap_services_duplicate_key, bekam %v", err)
			}
			if txt := err.Error(); strings.Contains(txt, marker) || strings.Contains(txt, "password") {
				t.Fatalf("Fehlertext verraet Eingabe: %q", txt)
			}
		})
	}
}

// Gleiche Schluessel in verschiedenen Objekten sind normal und erlaubt.
func TestFindBindingAllowsSameKeyInSiblingObjects(t *testing.T) {
	vcap := `{
	  "x": [{"name": "a", "credentials": {"k": {"v": 1}, "j": {"v": 2}, "list": [{"h": 1}, {"h": 2}]}},
	        {"name": "b", "credentials": {"k": 1}}],
	  "y": [{"name": "c", "credentials": {"k": 2}}]
	}`
	creds, err := findBinding(vcap, "a")
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := creds["k"].(map[string]any); !ok {
		t.Fatalf("Credentials: %v", creds)
	}
}

// Feldnamen gelten exakt: "Name"/"Credentials" sind nicht "name"/"credentials"
// (encoding/json wuerde Struct-Felder sonst ohne Ruecksicht auf Gross/Klein
// zuordnen, und der letzte Wert gewaenne).
func TestFindBindingUsesExactFieldNames(t *testing.T) {
	if _, err := findBinding(`{"x": [{"name": "zz", "Name": "a", "credentials": {}}]}`, "a"); categoryOf(err) != CatNotConfigured {
		t.Fatalf("Name in anderer Schreibweise darf nicht passen: %v", err)
	}
	if _, err := findBinding(`{"x": [{"NAME": "a", "credentials": {}}]}`, "a"); categoryOf(err) != CatNotConfigured {
		t.Fatalf("NAME darf nicht passen: %v", err)
	}
	creds, err := findBinding(`{"x": [{"name": "a", "credentials": {"p": "right"}, "Credentials": {"p": "wrong"}}]}`, "a")
	if err != nil || creds["p"] != "right" {
		t.Fatalf("falsche Credentials: %v %v", creds, err)
	}
	creds, err = findBinding(`{"x": [{"name": "a", "Credentials": {"p": "wrong"}, "credentials": {"p": "right"}}]}`, "a")
	if err != nil || creds["p"] != "right" {
		t.Fatalf("falsche Credentials (umgekehrte Reihenfolge): %v %v", creds, err)
	}
}

// Kaputte Eingaben bleiben config_invalid/vcap_services_malformed, auch wenn
// sie zusaetzlich doppelte Schluessel enthalten.
func TestFindBindingMalformedBeforeDuplicates(t *testing.T) {
	for _, vcap := range []string{
		`{"x": [], "x": [`,
		`{"x": [{"name": "a", "name": "a", "credentials": {}}]} {}`,
	} {
		_, err := findBinding(vcap, "a")
		if cat, detail := classify(err); cat != CatConfigInvalid || detail != "vcap_services_malformed" {
			t.Fatalf("%q: bekam %v", vcap, err)
		}
	}
}
