package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func bindungFuer(uri, user, pass string) bindung {
	var b bindung
	b.Name = "os"
	b.Credentials.URI = uri
	b.Credentials.Username, b.Credentials.Password = zahlOderText(user), zahlOderText(pass)
	return b
}

// Wie OpenSearch: ohne gueltige Zugangsdaten 401.
func geschuetzt() *httptest.Server {
	return httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if u, p, ok := r.BasicAuth(); !ok || u != "admin" || p != "geheim" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
}

func ohneGeheimnis(t *testing.T, name string, a *anmeldeBefund, host string) {
	t.Helper()
	roh, _ := json.Marshal(a)
	if strings.Contains(string(roh), "geheim") || strings.Contains(string(roh), host) {
		t.Errorf("%s: Befund enthaelt Zugangsdaten oder Adresse: %s", name, roh)
	}
}

func TestAnmeldung(t *testing.T) {
	srv := geschuetzt()
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "https://")

	fall := []struct {
		name, uri, user, pass string
		ohne, status          int
		fehler                string
	}{
		{"Felder", "https://" + host, "admin", "geheim", 401, 200, ""},
		{"nur uri", "https://admin:geheim@" + host, "", "", 401, 200, ""},
		{"falsches Passwort", "https://" + host, "admin", "falsch", 401, 401, ""},
		{"keine Zugangsdaten", "https://" + host, "", "", 0, 0, "keine-zugangsdaten"},
	}
	for _, f := range fall {
		a := anmeldung(bindungFuer(f.uri, f.user, f.pass))
		if a == nil || a.Zertifikat != "unbekannte-ca" || a.Ohne != f.ohne || a.Status != f.status || a.Fehler != f.fehler {
			t.Errorf("%s: got %+v, want zertifikat=unbekannte-ca ohne=%d status=%d fehler=%q",
				f.name, a, f.ohne, f.status, f.fehler)
			continue
		}
		ohneGeheimnis(t, f.name, a, host)
	}
}

// Ein offener Endpunkt antwortet auch ohne Zugangsdaten mit 200. Der Befund
// muss das zeigen (ohne=200), damit die Probe ihn nicht als Anmeldung zaehlt.
func TestAnmeldung_OffenerEndpunktIstErkennbar(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {}))
	defer srv.Close()
	a := anmeldung(bindungFuer(srv.URL, "admin", "geheim"))
	if a == nil || a.Ohne != 200 || a.Status != 200 {
		t.Errorf("got %+v, want ohne=200 status=200", a)
	}
}

// Eine Weiterleitung wird nicht verfolgt: die Zugangsdaten gehen nur an das
// gemessene Ziel, und der Status ist der des Ziels.
func TestAnmeldung_FolgtKeinerWeiterleitung(t *testing.T) {
	var angekommen bool
	fremd := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { angekommen = true }))
	defer fremd.Close()
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, fremd.URL, http.StatusFound)
	}))
	defer srv.Close()
	a := anmeldung(bindungFuer(srv.URL, "admin", "geheim"))
	if a == nil || a.Status != http.StatusFound || angekommen {
		t.Errorf("got %+v, fremdes Ziel erreicht: %v", a, angekommen)
	}
}

func TestAnmeldung_NurFuerHTTPS(t *testing.T) {
	for _, uri := range []string{"", "postgresql://u:p@db:5432/x", "http://h:80"} {
		if a := anmeldung(bindungFuer(uri, "u", "p")); a != nil {
			t.Errorf("%q: erwartet keine Anmeldeprobe, got %+v", uri, a)
		}
	}
}

// Ein Dienst, der die Verbindung annimmt, aber nie antwortet: der Handshake
// laeuft in die Frist, gemeldet als timeout - lokal, ohne fremdes Netz.
func TestAnmeldung_HaengenderHandshakeIstTimeout(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() { // liest alles, antwortet nie, bis der Client aufgibt
				io.Copy(io.Discard, c)
				c.Close()
			}()
		}
	}()
	start := time.Now()
	a := anmeldung(bindungFuer("https://u:geheim@"+l.Addr().String(), "", ""))
	if a == nil || a.Zertifikat != "timeout" {
		t.Errorf("got %+v, want zertifikat=timeout", a)
	}
	if d := time.Since(start); d > frist+2*time.Second {
		t.Errorf("Frist nicht eingehalten: %s", d)
	}
	ohneGeheimnis(t, "timeout", a, l.Addr().String())
}

// Ein Feld mit anderem JSON-Typ darf das Lesen der Bindungen nicht abbrechen,
// sonst fiele auch die TCP-Probe fuer PostgreSQL aus.
func TestAlleBindungen_FremderTypBrichtNichtAb(t *testing.T) {
	t.Setenv("VCAP_SERVICES", `{"x":[{"name":"db","credentials":{"uri":"postgresql://h:5432/d","username":42,"password":true}}]}`)
	if bs := alleBindungen(); len(bs) != 1 {
		t.Errorf("got %d Bindungen, want 1", len(bs))
	}
	if zs := ziele(); len(zs) != 1 {
		t.Errorf("got %d Ziele, want 1", len(zs))
	}
}

func TestZahlOderText_LoestEscapesAuf(t *testing.T) {
	var z zahlOderText
	for roh, want := range map[string]string{`"a\"b\\c"`: `a"b\c`, `5432`: "5432", `"9200"`: "9200"} {
		if err := json.Unmarshal([]byte(roh), &z); err != nil || string(z) != want {
			t.Errorf("%s: got %q, want %q", roh, z, want)
		}
	}
}

// Ein Zertifikat, das nicht zum Namen passt, ist nicht die dokumentierte
// Grenze: dann gehen keine Zugangsdaten heraus.
func TestAnmeldung_FalscherHostnameSendetNichts(t *testing.T) {
	var gesendet bool
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, _, ok := r.BasicAuth(); ok {
			gesendet = true
		}
	}))
	defer srv.Close()
	// Das Testzertifikat gilt fuer example.com und 127.0.0.1, nicht fuer localhost.
	port := srv.URL[strings.LastIndex(srv.URL, ":")+1:]
	a := anmeldung(bindungFuer("https://localhost:"+port, "admin", "geheim"))
	if a == nil || a.Zertifikat == "unbekannte-ca" || a.Status != 0 || gesendet {
		t.Errorf("got %+v, Zugangsdaten gesendet: %v", a, gesendet)
	}
}

// fqdn-uri geht vor uri, wie bei der TCP-Probe.
func TestAnmeldung_GleichesZielWieDieTCPProbe(t *testing.T) {
	srv := geschuetzt()
	defer srv.Close()
	b := bindungFuer("https://kurzname-gibt-es-nicht:9200", "admin", "geheim")
	b.Credentials.FqdnURI = srv.URL
	a := anmeldung(b)
	if a == nil || a.Ohne != 401 || a.Status != 200 {
		t.Errorf("got %+v, want Messung gegen fqdn-uri", a)
	}
}

// Auch wenn die Kette gilt (geprueft), muss die HTTP-Verbindung selbst den
// Hostnamen pruefen: frueher lief sie ohne jede Pruefung. Hier vertraut die
// Probe dem Testzertifikat, das aber nicht fuer "localhost" gilt - der
// Vorabcheck scheitert, und die HTTP-Verbindung darf nichts senden.
func TestAnmeldung_HTTPVerbindungPrueftAuchBeiBekannterCA(t *testing.T) {
	var gesendet bool
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, _, ok := r.BasicAuth(); ok {
			gesendet = true
		}
	}))
	defer srv.Close()
	wurzeln = x509.NewCertPool()
	wurzeln.AddCert(srv.Certificate())
	defer func() { wurzeln = nil }()

	// Gueltiger Name: geprueft, Anmeldung gemessen.
	a := anmeldung(bindungFuer(srv.URL, "admin", "geheim"))
	if a == nil || a.Zertifikat != "geprueft" || a.Status != 200 || !gesendet {
		t.Errorf("gueltiger Name: got %+v, gesendet %v", a, gesendet)
	}

	// Direkt gegen pruefeVerbindung: der HTTP-Pfad lehnt einen falschen
	// Namen ab, auch wenn die CA bekannt ist.
	cs := tls.ConnectionState{PeerCertificates: []*x509.Certificate{srv.Certificate()}}
	if err := pruefeVerbindung("localhost", cs); err == nil {
		t.Error("pruefeVerbindung: falscher Hostname bei bekannter CA angenommen")
	}
	// Und bei unbekannter CA ebenso.
	wurzeln = x509.NewCertPool()
	if err := pruefeVerbindung("localhost", cs); err == nil {
		t.Error("pruefeVerbindung: falscher Hostname bei unbekannter CA angenommen")
	}
	if err := pruefeVerbindung("127.0.0.1", cs); err != nil {
		t.Errorf("pruefeVerbindung: richtiger Name bei unbekannter CA abgelehnt: %v", err)
	}
}

func TestHTTPSZiel_WieDieTCPProbe(t *testing.T) {
	for _, f := range []struct {
		fqdn, uri string
		ok        bool
	}{
		{"https://a.svc.cluster.local:9200", "https://a:9200", true},
		{"postgresql://a.svc.cluster.local:5432/x", "https://a:9200", false}, // TCP misst fqdn-uri, also keine TLS-Probe auf uri
		{"", "https://a", false}, // kein Port: auch die TCP-Probe misst nicht
		{"", "https://a:9200", true},
	} {
		var b bindung
		b.Credentials.FqdnURI, b.Credentials.URI = f.fqdn, f.uri
		u := httpsZiel(b)
		if (u != nil) != f.ok {
			t.Errorf("%+v: got %v", f, u)
			continue
		}
		if u != nil {
			host, port, _ := adresse(b)
			if u.Hostname() != host || u.Port() != port {
				t.Errorf("%+v: TLS %s, TCP %s:%s", f, u.Host, host, port)
			}
		}
	}
}

func testZertifikat(t *testing.T, dns []string, ips []net.IP, ab, bis time.Time) tls.Certificate {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: "probe-test"},
		NotBefore: ab, NotAfter: bis, DNSNames: dns, IPAddresses: ips,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: k}
}

// Die Verbindung, die die Zugangsdaten traegt, prueft sich selbst. Der Server
// zeigt beim Vorabcheck ein passendes Zertifikat (unbekannte CA, toleriert)
// und ab der zweiten Verbindung ein falsches. Faellt VerifyConnection weg,
// gingen die Zugangsdaten an diese Gegenstelle - dieser Test schlaegt dann an.
// (Fund und Vorlage: Review Claude Fable.)
func TestAnmeldung_ZweiteVerbindungMitAnderemZertifikatErhaeltNichts(t *testing.T) {
	jetzt := time.Now()
	lokal := []net.IP{net.ParseIP("127.0.0.1")}
	gut := testZertifikat(t, nil, lokal, jetzt.Add(-time.Hour), jetzt.Add(time.Hour))
	for name, zweit := range map[string]tls.Certificate{
		"falscher Name": testZertifikat(t, []string{"anderer.example"}, nil, jetzt.Add(-time.Hour), jetzt.Add(time.Hour)),
		"abgelaufen":    testZertifikat(t, nil, lokal, jetzt.Add(-2*time.Hour), jetzt.Add(-time.Hour)),
	} {
		var verbindungen, mitZugang atomic.Int32
		srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if _, _, ok := r.BasicAuth(); ok {
				mitZugang.Add(1)
			}
		}))
		zweit := zweit
		srv.Listener = tls.NewListener(srv.Listener, &tls.Config{GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			if verbindungen.Add(1) == 1 {
				return &gut, nil
			}
			return &zweit, nil
		}})
		srv.Start()
		a := anmeldung(bindungFuer("https"+srv.URL[len("http"):], "admin", "geheim"))
		srv.Close()
		if a == nil || a.Zertifikat != "unbekannte-ca" || a.Fehler == "" || a.Ohne != 0 || mitZugang.Load() != 0 {
			t.Errorf("%s: got %+v, Anfragen mit Zugangsdaten: %d", name, a, mitZugang.Load())
		}
	}
}

// Steht der Benutzername im Feld und das Passwort nur in der uri, wird das
// Passwort aus der uri genommen.
func TestAnmeldung_PasswortAusDerURIWennDasFeldFehlt(t *testing.T) {
	srv := geschuetzt()
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "https://")
	a := anmeldung(bindungFuer("https://admin:geheim@"+host, "admin", ""))
	if a == nil || a.Status != 200 {
		t.Errorf("got %+v, want status=200", a)
	}
}
