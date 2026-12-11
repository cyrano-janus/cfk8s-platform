// Die Probe zu FINDINGS #32: kommt eine CF-Anwendung an den Dienst, den der
// Broker ihr gebunden hat?
//
// Sie spricht absichtlich KEIN Postgres. Gefragt ist der Netzweg, und den
// beantwortet ein TCP-Verbindungsversuch vollstaendig: kommt die Verbindung
// zustande, hat die Plattform sie erlaubt. Ein echter Treiber braeuchte eine
// Abhaengigkeit, die beim Staging geladen wird, und verwechselte am Ende
// Anmeldefehler mit Netzsperren.
//
// Auflösung und Verbindung werden GETRENNT gemeldet. Beide koennen scheitern,
// und sie bedeuten Verschiedenes: ein unaufloesbarer Name ist ein Befund ueber
// die Zugangsdaten des Brokers (#5), eine stumme Verbindung einer ueber die
// Netzregeln der Plattform (#32). Wer nur "geht nicht" misst, verwechselt sie.
package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"syscall"
	"time"
)

// Die Frist ist kurz und gehoert in die Messung selbst. Eine gesperrte
// Verbindung antwortet nicht - sie schweigt, bis das Betriebssystem aufgibt,
// und das sind Minuten. Wer ohne Frist misst, misst die Geduld des Kernels.
const frist = 5 * time.Second

type ziel struct {
	Dienst string `json:"dienst"`
	Quelle string `json:"quelle"` // welches Feld der Credentials die Adresse lieferte
	Host   string `json:"host"`
	Port   string `json:"port"`
}

type befund struct {
	ziel
	Aufgeloest bool     `json:"aufgeloest"`
	Adressen   []string `json:"adressen,omitempty"`
	Erreichbar bool     `json:"erreichbar"`
	Dauer      string   `json:"dauer"`
	Fehler     string   `json:"fehler,omitempty"`
}

// Der Broker liefert den Port mal als Zahl, mal als Zeichenkette. Beides ist
// gueltiges JSON, und ein Typ, der nur eines kennt, laesst die Probe still
// leerlaufen - gemessen am 2026-09-23: "port": "5432".
type zahlOderText string

func (z *zahlOderText) UnmarshalJSON(b []byte) error {
	// Erst als Zeichenkette, damit Escapes (etwa \" in einem Passwort)
	// richtig aufgeloest werden; alles andere roh.
	var text string
	if json.Unmarshal(b, &text) == nil {
		*z = zahlOderText(text)
		return nil
	}
	*z = zahlOderText(strings.Trim(string(b), `"`))
	return nil
}

type bindung struct {
	Name        string `json:"name"`
	Credentials struct {
		Host     string       `json:"host"`
		Port     zahlOderText `json:"port"`
		FqdnURI  string       `json:"fqdn-uri"`
		URI      string       `json:"uri"`
		Username zahlOderText `json:"username"`
		Password zahlOderText `json:"password"`
	} `json:"credentials"`
}

// Zweite Frage, nur fuer Bindungen mit https-uri (etwa OpenSearch): kommt die
// Anwendung nicht nur durch, sondern auch HINEIN? Ein offener Port sagt nichts
// darueber, ob TLS-Handshake und Anmeldung mit den gebundenen Zugangsdaten
// gelingen.
//
// Drei getrennte Messungen, damit ein Befund nicht den anderen verdeckt:
//   - zertifikat: der TLS-Handshake mit den Wurzelzertifikaten des
//     Containers - das, was eine Anwendung ohne eigene Vorkehrung erlebt. Der
//     Broker gibt die CA nicht ins Binding (docs/de/known-issues.md im
//     Broker), also ist "unbekannte-ca" der erwartete Befund; aendert er sich,
//     hat sich die Grenze verschoben.
//   - ohne: GET / ohne Zugangsdaten. Nur wenn der Dienst hier ablehnt (401),
//     beweist ein 200 mit Zugangsdaten die Anmeldung und nicht bloss einen
//     offenen Endpunkt.
//   - status: GET / mit den gebundenen Zugangsdaten.
//
// Die beiden HTTP-Fragen pruefen das Zertifikat ihrer eigenen Verbindung
// (pruefeVerbindung): toleriert wird allein die unbekannte CA - sonst liesse
// sich die Anmeldung gar nicht beurteilen -, Hostname und Gueltigkeit nicht.
// Sie folgen KEINER Weiterleitung: sonst koennten die Zugangsdaten das
// gemessene Ziel verlassen, und ein 200 kaeme von woanders.
//
// Keine Zugangsdaten und keine Adresse im Befund: Fehler werden nur nach
// ihrer Art gemeldet, ermittelt am Fehlertyp, nicht am Text - Fehlertexte von
// net/http enthalten die URL.
type anmeldeBefund struct {
	Dienst     string `json:"dienst"`
	Zertifikat string `json:"zertifikat"` // geprueft | unbekannte-ca | hostname | zertifikat-ungueltig | timeout | abgewiesen | anders
	Ohne       int    `json:"ohne"`       // HTTP-Status ohne Zugangsdaten, 0 = keine Antwort
	Status     int    `json:"status"`     // HTTP-Status mit Zugangsdaten, 0 = keine Antwort
	Fehler     string `json:"fehler,omitempty"`
}

func fehlerArt(err error) string {
	var ua x509.UnknownAuthorityError
	var hn x509.HostnameError
	var ci x509.CertificateInvalidError
	var ne net.Error
	switch {
	case errors.As(err, &ua):
		return "unbekannte-ca"
	case errors.As(err, &hn):
		return "hostname"
	case errors.As(err, &ci):
		return "zertifikat-ungueltig"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "abgewiesen"
	case errors.As(err, &ne) && ne.Timeout():
		return "timeout"
	}
	return "anders"
}

// wurzeln sind die Vertrauensanker; nil heisst: die des Containers. Nur
// Tests setzen sie.
var wurzeln *x509.CertPool

// https-Ziel mit genau der Auswahl der TCP-Probe (adresse): die erste
// auswertbare uri in der Reihenfolge fqdn-uri, uri. Ist das kein https mit
// Port, gibt es keine Anmeldeprobe - beide Proben messen immer dasselbe Ziel.
func httpsZiel(b bindung) *url.URL {
	for _, roh := range []string{b.Credentials.FqdnURI, b.Credentials.URI} {
		if roh == "" {
			continue
		}
		u, err := url.Parse(roh)
		if err != nil || u.Hostname() == "" {
			continue
		}
		if u.Scheme != "https" || u.Port() == "" {
			return nil
		}
		return u
	}
	return nil
}

// pruefeVerbindung prueft das Zertifikat der Verbindung, die tatsaechlich die
// Zugangsdaten traegt. Voll, wenn die Kette zu einem Vertrauensanker fuehrt.
// Fuehrt sie nicht hin, wird NUR das toleriert - die bekannte Grenze, die CA
// fehlt im Binding -, Hostname und Gueltigkeitszeitraum gelten weiter.
//
// Der Name kommt aus der URL, nicht aus dem Verbindungszustand: bei einer
// IP-Adresse sendet Go keine SNI, und cs.ServerName bliebe leer.
func pruefeVerbindung(name string, cs tls.ConnectionState) error {
	if len(cs.PeerCertificates) == 0 {
		return errors.New("kein Zertifikat")
	}
	blatt := cs.PeerCertificates[0]
	zwischen := x509.NewCertPool()
	for _, c := range cs.PeerCertificates[1:] {
		zwischen.AddCert(c)
	}
	_, err := blatt.Verify(x509.VerifyOptions{DNSName: name, Roots: wurzeln, Intermediates: zwischen})
	var ua x509.UnknownAuthorityError
	if err == nil || !errors.As(err, &ua) {
		return err
	}
	if err := blatt.VerifyHostname(name); err != nil {
		return err
	}
	if jetzt := time.Now(); jetzt.Before(blatt.NotBefore) || jetzt.After(blatt.NotAfter) {
		return x509.CertificateInvalidError{Cert: blatt, Reason: x509.Expired}
	}
	return nil
}

func anmeldung(b bindung) *anmeldeBefund {
	u := httpsZiel(b)
	if u == nil {
		return nil
	}
	a := &anmeldeBefund{Dienst: b.Name}
	user, pass := string(b.Credentials.Username), string(b.Credentials.Password)
	// Was in den Feldern fehlt, notfalls aus einer der uris - unabhaengig
	// davon, welche das Ziel stellt, und je Wert einzeln.
	for _, roh := range []string{b.Credentials.FqdnURI, b.Credentials.URI} {
		v, err := url.Parse(roh)
		if err != nil || v.User == nil {
			continue
		}
		if user == "" {
			user = v.User.Username()
		}
		if p, ok := v.User.Password(); ok && pass == "" {
			pass = p
		}
		break
	}
	host := u.Host
	var err error

	// 1. Handshake mit Pruefung - nur das Zertifikat, kein HTTP.
	d := &net.Dialer{Timeout: frist}
	if c, err := tls.DialWithDialer(d, "tcp", host, &tls.Config{ServerName: u.Hostname(), RootCAs: wurzeln}); err != nil {
		a.Zertifikat = fehlerArt(err)
		// Zugangsdaten gehen ohne Pruefung nur heraus, wenn genau die
		// dokumentierte Grenze vorliegt: ein Zertifikat einer CA, die der
		// Container nicht kennt. Falscher Hostname, ungueltiges Zertifikat
		// oder kein Handshake: abbrechen, nichts senden. Gegen eine CA
		// pruefen kann die Probe nicht - der Broker gibt sie nicht ins
		// Binding. Ein Gegenueber, das sich im Cluster-Netz als der Dienst
		// ausgibt, bleibt damit eine Grenze dieser Probe (wie jeder App ohne
		// CA).
		if a.Zertifikat != "unbekannte-ca" {
			return a
		}
	} else {
		c.Close()
		a.Zertifikat = "geprueft"
	}

	if user == "" {
		a.Fehler = "keine-zugangsdaten"
		return a
	}
	ziel := url.URL{Scheme: "https", Host: host, Path: "/"}
	c := &http.Client{
		Timeout: frist,
		Transport: &http.Transport{
			// InsecureSkipVerify schaltet nur die eingebaute Pruefung ab;
			// VerifyConnection prueft dieselbe Verbindung selbst (siehe dort).
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, VerifyConnection: func(cs tls.ConnectionState) error { return pruefeVerbindung(u.Hostname(), cs) }}, //nolint:gosec
		},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	frage := func(mitZugang bool) (int, error) {
		req, _ := http.NewRequest(http.MethodGet, ziel.String(), nil)
		if mitZugang {
			req.SetBasicAuth(user, pass)
		}
		res, err := c.Do(req)
		if err != nil {
			return 0, err
		}
		res.Body.Close()
		return res.StatusCode, nil
	}
	if a.Ohne, err = frage(false); err != nil {
		a.Fehler = "ohne: " + fehlerArt(err)
		return a
	}
	if a.Status, err = frage(true); err != nil {
		a.Fehler = "mit: " + fehlerArt(err)
	}
	return a
}

func alleBindungen() []bindung {
	var gruppen map[string][]bindung
	if json.Unmarshal([]byte(os.Getenv("VCAP_SERVICES")), &gruppen) != nil {
		return nil
	}
	var out []bindung
	for _, bs := range gruppen {
		out = append(out, bs...)
	}
	return out
}

// Bevorzugt wird der vollstaendige Name aus fqdn-uri. Das Feld `host` traegt
// auf dieser Plattform den Kurznamen des Service-Objekts ohne Namespace; aus
// einem CF-Container ist er nicht aufloesbar, und eine Probe, die daran
// scheitert, misst die Namensaufloesung statt der Netzregel.
func adresse(b bindung) (host, port, quelle string) {
	for _, kandidat := range []struct{ feld, roh string }{
		{"fqdn-uri", b.Credentials.FqdnURI},
		{"uri", b.Credentials.URI},
	} {
		if kandidat.roh == "" {
			continue
		}
		u, err := url.Parse(kandidat.roh)
		if err != nil || u.Hostname() == "" {
			continue
		}
		return u.Hostname(), u.Port(), kandidat.feld
	}
	return b.Credentials.Host, string(b.Credentials.Port), "host/port"
}

// VCAP_SERVICES ist nach Diensttyp gruppiert; jede Gruppe ist eine Liste von
// Bindungen. Welche Typen es gibt, weiss die Anwendung nicht - deshalb ueber
// alle laufen statt einen Namen zu raten.
func ziele() []ziel {
	roh := os.Getenv("VCAP_SERVICES")
	if roh == "" {
		return nil
	}
	var gruppen map[string][]bindung
	if err := json.Unmarshal([]byte(roh), &gruppen); err != nil {
		log.Printf("PROBE VCAP_SERVICES nicht lesbar: %v", err)
		return nil
	}
	var out []ziel
	for _, bindungen := range gruppen {
		for _, b := range bindungen {
			host, port, quelle := adresse(b)
			if host == "" || port == "" {
				log.Printf("PROBE Bindung %q ohne brauchbare Adresse", b.Name)
				continue
			}
			out = append(out, ziel{Dienst: b.Name, Quelle: quelle, Host: host, Port: port})
		}
	}
	return out
}

func pruefe(z ziel) befund {
	b := befund{ziel: z}
	start := time.Now()

	if adr, err := net.LookupHost(z.Host); err == nil {
		b.Aufgeloest, b.Adressen = true, adr
	} else {
		b.Fehler = "Namensaufloesung: " + err.Error()
		b.Dauer = time.Since(start).Round(time.Millisecond).String()
		return b
	}

	c, err := net.DialTimeout("tcp", net.JoinHostPort(z.Host, z.Port), frist)
	b.Dauer = time.Since(start).Round(time.Millisecond).String()
	if err != nil {
		b.Fehler = "Verbindung: " + err.Error()
		return b
	}
	c.Close()
	b.Erreichbar = true
	return b
}

func alleBefunde() []befund {
	zs := ziele()
	out := make([]befund, 0, len(zs))
	for _, z := range zs {
		out = append(out, pruefe(z))
	}
	return out
}

func main() {
	// Erst messen, dann lauschen, und das Ergebnis ins Log: eine Anwendung,
	// die ihren Dienst nicht erreicht, ist auf einer abgeschotteten Plattform
	// oft auch von aussen nicht erreichbar. Was im Log steht, holt `cf logs`
	// trotzdem heraus.
	for _, b := range alleBefunde() {
		roh, _ := json.Marshal(b)
		log.Printf("PROBE %s", roh)
	}
	// Die Anmeldeprobe kann je Bindung mehrere Fristen dauern; im Hintergrund,
	// damit der Health Check nicht auf sie wartet.
	go func() {
		for _, b := range alleBindungen() {
			if a := anmeldung(b); a != nil {
				roh, _ := json.Marshal(a)
				log.Printf("PROBE-TLS %s", roh)
			}
		}
	}()

	mux := http.NewServeMux()
	// Der Health Check darf NICHT von der Messung abhaengen. Sonst stirbt die
	// Anwendung an einem gesperrten Netzweg, und die Plattform meldet einen
	// Startabbruch statt eines Messwertes - genau die Verwechslung, die den
	// Befund #32 lange verdeckt hat.
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprintln(w, "ok")
	})
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(alleBefunde())
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	log.Fatal(http.ListenAndServe(":"+port, mux))
}
