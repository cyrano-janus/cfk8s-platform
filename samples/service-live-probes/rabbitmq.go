package main

// RabbitMQ: echter Ende-zu-Ende-Durchlauf. Eine servergenannte, exklusive,
// selbstloeschende Queue; eine Nachricht mit zufaelligem Nonce; Publisher
// Confirm vom Broker; dieselbe Nachricht wieder lesen und vergleichen;
// Queue loeschen. Alles innerhalb der Frist - laeuft sie ab, wird die
// Verbindung hart geschlossen.
//
// TLS (amqps) mit Standardpruefung ist der Normalfall. Klartext-AMQP nur mit
// ausdruecklichem Test-Opt-in PROBE_RABBITMQ_ALLOW_PLAINTEXT=true und nur zu
// privaten/Loopback-Adressen. Es gibt keinen stillen Wechsel zwischen beiden.

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"net"
	"net/url"
	"strings"
	"sync"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
)

type amqpTarget struct {
	host, port, user, pass, vhost string
	useTLS                        bool
}

// amqpTargetFrom: mit `uri` bestimmt deren Schema TLS (amqps) oder Klartext
// (amqp). Ohne `uri` werden host, port, username, password (und optional
// vhost) gelesen; eine solche Bindung sagt nichts ueber TLS aus und gilt
// daher als Klartext-AMQP.
func amqpTargetFrom(creds map[string]any, allowPlain bool) (amqpTarget, error) {
	var t amqpTarget
	raw, hasURI, err := credString(creds, "uri")
	if err != nil {
		return t, err
	}
	if hasURI {
		u, perr := url.Parse(raw)
		if perr != nil {
			return t, fail(CatConfigInvalid, "malformed_uri", nil)
		}
		switch u.Scheme {
		case "amqps":
			t.useTLS = true
		case "amqp":
		default:
			return t, fail(CatConfigInvalid, "uri_scheme_not_amqp", nil)
		}
		t.host, t.port = u.Hostname(), u.Port()
		t.user = u.User.Username()
		t.pass, _ = u.User.Password()
		t.vhost = strings.TrimPrefix(u.Path, "/") // Path ist bereits dekodiert: %2F -> /
	} else {
		for _, f := range []struct {
			key string
			dst *string
		}{{"host", &t.host}, {"port", &t.port}, {"username", &t.user}, {"password", &t.pass}, {"vhost", &t.vhost}} {
			v, _, err := credString(creds, f.key)
			if err != nil {
				return t, err
			}
			*f.dst = v
		}
	}
	if t.vhost == "" {
		t.vhost = "/"
	}
	switch {
	case t.host == "":
		return t, fail(CatConfigInvalid, "missing_field=host", nil)
	case !validPort(t.port):
		return t, fail(CatConfigInvalid, "missing_field=port", nil)
	case t.user == "" || t.pass == "":
		return t, fail(CatConfigInvalid, "missing_field=credentials", nil)
	}
	if !t.useTLS && !allowPlain {
		return t, fail(CatPlaintextRefused, "binding_is_plain_amqp", nil)
	}
	return t, nil
}

// privateAddrs loest den Namen auf und verlangt, dass JEDE Adresse privat
// oder Loopback ist. Verbunden wird danach mit genau diesen Adressen, nicht
// mit einer zweiten Aufloesung.
func privateAddrs(ctx context.Context, host string) ([]net.IP, error) {
	addrs, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if err != nil {
		return nil, err
	}
	if len(addrs) == 0 {
		return nil, fail(CatDNS, "no_addresses", nil)
	}
	out := make([]net.IP, 0, len(addrs))
	for _, a := range addrs {
		a = a.Unmap()
		if !(a.IsPrivate() || a.IsLoopback()) {
			return nil, fail(CatPlaintextRefused, "plaintext_target_not_private", nil)
		}
		out = append(out, net.IP(a.AsSlice()))
	}
	return out, nil
}

// dialAMQP liefert die Verbindung fuer die Bibliothek (conn) und die
// darunterliegende TCP-Verbindung (raw). Bei TLS sind es zwei verschiedene
// Objekte; im Klartext dieselbe. Fuer den harten Abbruch wird immer raw
// geschlossen: tls.Conn.Close versucht erst ein close_notify zu schreiben und
// kann dabei hinter einem haengenden Write warten.
func dialAMQP(ctx context.Context, t amqpTarget, roots *x509.CertPool) (net.Conn, net.Conn, error) {
	var d net.Dialer
	if t.useTLS {
		raw, err := d.DialContext(ctx, "tcp", net.JoinHostPort(t.host, t.port))
		if err != nil {
			return nil, nil, err
		}
		tc := tls.Client(raw, newTLSConfig(t.host, roots))
		if err := tc.HandshakeContext(ctx); err != nil {
			raw.Close()
			return nil, nil, err
		}
		return tc, raw, nil
	}
	ips, err := privateAddrs(ctx, t.host)
	if err != nil {
		return nil, nil, err
	}
	var last error
	for _, ip := range ips {
		c, err := d.DialContext(ctx, "tcp", net.JoinHostPort(ip.String(), t.port))
		if err == nil {
			return c, c, nil
		}
		last = err
	}
	return nil, nil, last
}

// hardCloser haelt die rohe TCP-Verbindung einer Pruefung fest, damit sie bei
// Fristablauf oder Abbruch von aussen geschlossen werden kann - das loest
// jeden blockierten Lese- oder Schreibaufruf. Close laeuft nie unter der
// Sperre; nach close() nimmt set keine Verbindung mehr an.
type hardCloser struct {
	mu     sync.Mutex
	raw    net.Conn
	closed bool
}

// set registriert c. false heisst: bereits geschlossen - der Aufrufer muss c
// selbst schliessen und abbrechen.
func (h *hardCloser) set(c net.Conn) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return false
	}
	h.raw = c
	return true
}

func (h *hardCloser) close() {
	h.mu.Lock()
	c := h.raw
	h.raw, h.closed = nil, true
	h.mu.Unlock()
	if c != nil {
		_ = c.Close()
	}
}

func amqpErr(err error) error {
	var ae *amqp.Error
	if errors.As(err, &ae) && (ae.Code == amqp.AccessRefused || ae.Code == amqp.NotAllowed) {
		return fail(CatAuth, "", err)
	}
	return sanitize(err) // net.OpError u. a. nennen Adresse/Port im Text
}

func rabbitCheck(t amqpTarget, roots *x509.CertPool) CheckFunc {
	return func(ctx context.Context) (_ string, err error) {
		// Nach Fristablauf/Abbruch ist das die Ursache; was die Bibliothek
		// danach meldet (geschlossene Verbindung), ist Folge.
		defer func() {
			if err != nil && ctx.Err() != nil {
				err = fail(CatTimeout, "", ctx.Err())
			}
		}()

		// Die rohe TCP-Verbindung wird festgehalten, damit sie bei
		// Fristablauf oder Abbruch hart geschlossen werden kann.
		var hc hardCloser
		stop := context.AfterFunc(ctx, hc.close)
		defer stop()
		defer hc.close()

		cfg := amqp.Config{
			SASL:      []amqp.Authentication{&amqp.PlainAuth{Username: t.user, Password: t.pass}},
			Vhost:     t.vhost,
			Heartbeat: 10 * time.Second,
			Locale:    "en_US",
			// TLS macht dialAMQP selbst; der Bibliothek wird eine fertige
			// Verbindung uebergeben, daher steht unten amqp://.
			Dial: func(string, string) (net.Conn, error) {
				c, raw, err := dialAMQP(ctx, t, roots)
				if err != nil {
					return nil, err
				}
				if dl, ok := ctx.Deadline(); ok {
					_ = c.SetDeadline(dl)
				}
				// Ist der Kontext schon vorbei, ist hc.close womoeglich schon
				// gelaufen und set lehnt ab: dann hier selbst hart schliessen.
				if !hc.set(raw) || ctx.Err() != nil {
					_ = raw.Close()
					if err := ctx.Err(); err != nil {
						return nil, err
					}
					return nil, context.Canceled
				}
				return c, nil
			},
		}
		// Die URL traegt keine Zugangsdaten - SASL und Vhost kommen aus cfg.
		conn, err := amqp.DialConfig("amqp://"+net.JoinHostPort(t.host, t.port), cfg)
		if err != nil {
			return "", amqpErr(err)
		}
		defer conn.Close()

		ch, err := conn.Channel()
		if err != nil {
			return "", amqpErr(err)
		}
		defer ch.Close()
		confirms := ch.NotifyPublish(make(chan amqp.Confirmation, 1))
		returns := ch.NotifyReturn(make(chan amqp.Return, 1))
		if err := ch.Confirm(false); err != nil {
			return "", fail(CatProtocol, "confirm_mode_unavailable", err)
		}

		// name "", durable=false, autoDelete=true, exclusive=true, noWait=false
		q, err := ch.QueueDeclare("", false, true, true, false, nil)
		if err != nil {
			return "", amqpErr(err)
		}
		if q.Name == "" {
			return "", fail(CatProtocol, "no_server_named_queue", nil)
		}

		nonce := rand.Text()
		if err := ch.PublishWithContext(ctx, "", q.Name, true, false, amqp.Publishing{
			ContentType:  "text/plain",
			DeliveryMode: amqp.Transient,
			MessageId:    nonce,
			Body:         []byte(nonce),
		}); err != nil {
			return "", amqpErr(err)
		}
		select {
		case <-returns:
			return "", fail(CatUnexpected, "message_returned_unroutable", nil)
		case c, ok := <-confirms:
			if !ok {
				return "", fail(CatProtocol, "channel_closed_before_confirm", nil)
			}
			if !c.Ack {
				return "", fail(CatUnexpected, "publish_nacked", nil)
			}
		case <-ctx.Done():
			return "", ctx.Err()
		}

		// autoAck=false, exclusive=true
		deliveries, err := ch.Consume(q.Name, "", false, true, false, false, nil)
		if err != nil {
			return "", amqpErr(err)
		}
		select {
		case d, ok := <-deliveries:
			if !ok {
				return "", fail(CatProtocol, "consumer_closed", nil)
			}
			if string(d.Body) != nonce || d.MessageId != nonce {
				return "", fail(CatUnexpected, "nonce_mismatch", nil)
			}
			if err := d.Ack(false); err != nil {
				return "", amqpErr(err)
			}
		case <-ctx.Done():
			return "", ctx.Err()
		}

		// Aufraeumen ist Teil der Pruefung. Exklusiv und auto-delete raeumen
		// die Queue ohnehin beim Schliessen ab; scheitert das ausdrueckliche
		// Loeschen, stimmt trotzdem etwas nicht.
		if _, err := ch.QueueDelete(q.Name, false, false, false); err != nil {
			return "", fail(CatProtocol, "queue_cleanup_failed", err)
		}
		return "publish_confirm_consume=ok", nil
	}
}
