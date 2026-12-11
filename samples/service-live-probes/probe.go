package main

// Fehlerkategorien. Nach aussen (Log, /status, /readyz) gelangen NUR diese
// festen Kategorien und ein Detail, das im Code als Konstante steht. Rohe
// Fehlertexte von Treibern, URLs, Hosts, Antwortkoerper oder Zugangsdaten
// verlassen das Programm nie - auch nicht ueber error.Error().

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net"
)

type Category string

const (
	CatOK               Category = "ok"
	CatPending          Category = "pending"
	CatNotConfigured    Category = "not_configured"
	CatConfigInvalid    Category = "config_invalid"
	CatBindingAmbiguous Category = "binding_ambiguous"
	CatPlaintextRefused Category = "plaintext_refused"
	CatDNS              Category = "dns"
	CatConnect          Category = "connect"
	CatTimeout          Category = "timeout"
	CatTLS              Category = "tls"
	CatAuth             Category = "auth"
	CatUnexpected       Category = "unexpected_result"
	CatClusterUnhealthy Category = "cluster_unhealthy"
	CatPGVector         Category = "pgvector_unavailable"
	CatProtocol         Category = "protocol"
	CatInternal         Category = "internal"
)

// probeError traegt eine Kategorie und ein festes Detail. Die Ursache bleibt
// fuer errors.Is/As erreichbar, erscheint aber nie im Text.
type probeError struct {
	cat    Category
	detail string // nur Konstanten aus diesem Programm, nie Eingabedaten
	err    error
}

func (e *probeError) Error() string {
	if e.detail == "" {
		return string(e.cat)
	}
	return string(e.cat) + ": " + e.detail
}

func (e *probeError) Unwrap() error { return e.err }

func fail(cat Category, detail string, cause error) error {
	return &probeError{cat: cat, detail: detail, err: cause}
}

// sanitize verpackt einen rohen Treiber-/Transportfehler an der Pruefgrenze in
// einen probeError mit derselben Kategorie und demselben Detail, die classify
// liefern wuerde. Damit ist auch error.Error() fuer Aufrufer sicher (keine URL,
// kein Host); die Ursache bleibt ueber errors.Is/As erreichbar.
func sanitize(err error) error {
	if err == nil {
		return nil
	}
	var pe *probeError
	if errors.As(err, &pe) {
		return err
	}
	cat, detail := classify(err)
	return fail(cat, detail, err)
}

// classify ordnet einen Fehler einer Kategorie zu. Dienstspezifische Faelle
// (Anmeldung bei Postgres/RabbitMQ) haben die Pruefungen bereits in einen
// probeError verpackt; hier bleibt das Allgemeine.
func classify(err error) (Category, string) {
	if err == nil {
		return CatOK, ""
	}
	var pe *probeError
	if errors.As(err, &pe) {
		return pe.cat, pe.detail
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return CatTimeout, ""
	}
	var (
		verr *tls.CertificateVerificationError
		uae  x509.UnknownAuthorityError
		hne  x509.HostnameError
		cie  x509.CertificateInvalidError
		rhe  tls.RecordHeaderError
		ale  tls.AlertError
	)
	switch {
	case errors.As(err, &verr), errors.As(err, &uae), errors.As(err, &hne), errors.As(err, &cie):
		return CatTLS, "certificate_verification"
	case errors.As(err, &rhe), errors.As(err, &ale):
		return CatTLS, "handshake"
	}
	var dnsErr *net.DNSError
	if errors.As(err, &dnsErr) {
		return CatDNS, ""
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return CatTimeout, ""
	}
	var oe *net.OpError
	if errors.As(err, &oe) {
		return CatConnect, ""
	}
	return CatProtocol, ""
}

// newTLSConfig: Standardpruefung von Kette und Name. roots == nil heisst
// System-Trust; ein gesetzter Override ERSETZT den System-Trust.
func newTLSConfig(serverName string, roots *x509.CertPool) *tls.Config {
	return &tls.Config{
		MinVersion: tls.VersionTLS12,
		ServerName: serverName,
		RootCAs:    roots,
	}
}
