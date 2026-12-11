package main

import (
	"context"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestAMQPTargetFromURI(t *testing.T) {
	tg, err := amqpTargetFrom(map[string]any{
		"uri":  "amqps://u:p@mq.example.invalid:5671/team%2Fa?cacertfile=/x&verify=verify_none",
		"host": "ignored.example.invalid",
	}, false)
	if err != nil {
		t.Fatal(err)
	}
	if !tg.useTLS || tg.host != "mq.example.invalid" || tg.port != "5671" || tg.vhost != "team/a" || tg.user != "u" || tg.pass != "p" {
		t.Fatalf("Ziel: %+v", tg)
	}

	tg, err = amqpTargetFrom(map[string]any{"uri": "amqps://u:p@mq.example.invalid:5671"}, false)
	if err != nil || tg.vhost != "/" {
		t.Fatalf("Standard-vhost: %q %v", tg.vhost, err)
	}
	tg, err = amqpTargetFrom(map[string]any{"uri": "amqps://u:p@mq.example.invalid:5671/%2F"}, false)
	if err != nil || tg.vhost != "/" {
		t.Fatalf("vhost %%2F: %q %v", tg.vhost, err)
	}
}

func TestAMQPPlaintextIsNeverSilent(t *testing.T) {
	hostPort := map[string]any{"host": "mq.example.invalid", "port": "5672", "username": "u", "password": "p"}
	plainURI := map[string]any{"uri": "amqp://u:p@mq.example.invalid:5672/"}

	for name, creds := range map[string]map[string]any{"host/port": hostPort, "amqp uri": plainURI} {
		t.Run(name, func(t *testing.T) {
			if _, err := amqpTargetFrom(creds, false); categoryOf(err) != CatPlaintextRefused {
				t.Fatalf("ohne Opt-in: erwartet plaintext_refused, bekam %v", err)
			}
			tg, err := amqpTargetFrom(creds, true)
			if err != nil || tg.useTLS {
				t.Fatalf("mit Opt-in: %+v %v", tg, err)
			}
		})
	}
}

func TestAMQPTargetRejectsIncompleteBindings(t *testing.T) {
	for name, creds := range map[string]map[string]any{
		"no port in uri":    {"uri": "amqps://u:p@mq.example.invalid/"},
		"no password":       {"uri": "amqps://u@mq.example.invalid:5671/"},
		"foreign scheme":    {"uri": "https://u:p@mq.example.invalid:5671/"},
		"host without port": {"host": "mq.example.invalid", "username": "u", "password": "p"},
		"no credentials":    {"host": "mq.example.invalid", "port": 5672},
		"port not numeric":  {"host": "mq.example.invalid", "port": "amqp", "username": "u", "password": "p"},
		"nothing":           {},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := amqpTargetFrom(creds, true); categoryOf(err) != CatConfigInvalid {
				t.Fatalf("erwartet config_invalid, bekam %v", err)
			}
		})
	}
}

func TestPlaintextOnlyToPrivateAddresses(t *testing.T) {
	ctx := context.Background()
	for _, host := range []string{"10.1.2.3", "192.168.0.1", "172.16.0.1", "127.0.0.1", "fd00::1", "::1"} {
		if _, err := privateAddrs(ctx, host); err != nil {
			t.Errorf("%s sollte erlaubt sein: %v", host, err)
		}
	}
	// Dokumentations- und sonstige oeffentliche Adressen: abgelehnt, ohne Verbindungsversuch.
	for _, host := range []string{"192.0.2.10", "198.51.100.7", "2001:db8::1", "169.254.1.1", "0.0.0.0"} {
		if _, err := privateAddrs(ctx, host); categoryOf(err) != CatPlaintextRefused {
			t.Errorf("%s muss abgelehnt werden, bekam %v", host, err)
		}
	}
}

// Ein lokaler TLS-Server, der kein AMQP spricht: mit fremder CA muss der
// TLS-Handshake scheitern, mit der richtigen CA erst das AMQP-Protokoll.
// Beides darf nie als bestanden gelten.
func TestAMQPSVerifiesServerCertificate(t *testing.T) {
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	srv.Config.ErrorLog = log.New(io.Discard, "", 0)
	srv.Config.ReadHeaderTimeout = 200 * time.Millisecond // AMQP-Header hat kein Zeilenende
	srv.StartTLS()
	defer srv.Close()

	hostPort := strings.TrimPrefix(srv.URL, "https://")
	tg, err := amqpTargetFrom(map[string]any{"uri": "amqps://u:p@" + hostPort + "/"}, false)
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, err = rabbitCheck(tg, poolFromPEM(t, unrelatedCAPEM(t)))(ctx)
	if categoryOf(err) != CatTLS {
		t.Fatalf("fremde CA: erwartet tls, bekam %v", err)
	}

	_, err = rabbitCheck(tg, poolFromPEM(t, certPEM(srv.Certificate())))(ctx)
	if err == nil {
		t.Fatal("Nicht-AMQP-Server darf nicht bestehen")
	}
	if c := categoryOf(err); c == CatTLS || c == CatOK {
		t.Fatalf("mit richtiger CA darf es kein TLS-Fehler sein, bekam %s", c)
	}
}
