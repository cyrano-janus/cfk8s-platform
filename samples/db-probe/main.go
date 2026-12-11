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
		Username string       `json:"username"`
		Password string       `json:"password"`
	} `json:"credentials"`
}

// Zweite Frage, nur fuer Bindungen mit https-uri (etwa OpenSearch): kommt die
// Anwendung nicht nur durch, sondern auch HINEIN? Ein offener Port sagt nichts
// darueber, ob TLS-Handshake und Anmeldung mit den gebundenen Zugangsdaten
// gelingen.
//
// Gemessen wird zweimal. Erst mit den Wurzelzertifikaten des Containers: das
// ist, was eine Anwendung ohne eigene Vorkehrung erlebt. Der Broker gibt die
// CA nicht ins Binding (docs/de/known-issues.md im Broker), also ist hier
// "unbekannte-ca" der erwartete Befund - aendert er sich, hat sich die Grenze
// verschoben. Dann ohne Zertifikatspruefung: nur so laesst sich die Anmeldung
// selbst beurteilen. Der HTTP-Status sagt es: 200 angenommen, 401 abgelehnt.
//
// Keine Zugangsdaten und keine Adresse im Befund: Fehler werden nur nach
// ihrer Art gemeldet, weil Fehlertexte von net/http die URL enthalten.
type anmeldeBefund struct {
	Dienst     string `json:"dienst"`
	Zertifikat string `json:"zertifikat"` // geprueft | unbekannte-ca | fehler
	Status     int    `json:"status"`
	Fehler     string `json:"fehler,omitempty"`
}

func fehlerArt(err error) string {
	var ua x509.UnknownAuthorityError
	var hn x509.HostnameError
	var ci x509.CertificateInvalidError
	switch {
	case errors.As(err, &ua):
		return "unbekannte-ca"
	case errors.As(err, &hn):
		return "hostname"
	case errors.As(err, &ci):
		return "zertifikat-ungueltig"
	case strings.Contains(err.Error(), "timeout"):
		return "timeout"
	case strings.Contains(err.Error(), "refused"):
		return "abgewiesen"
	}
	return "anders"
}

func anmeldung(b bindung) *anmeldeBefund {
	u, err := url.Parse(b.Credentials.URI)
	if err != nil || u.Scheme != "https" || u.Host == "" {
		return nil
	}
	user, pass := b.Credentials.Username, b.Credentials.Password
	if user == "" && u.User != nil {
		user = u.User.Username()
		pass, _ = u.User.Password()
	}
	ziel := url.URL{Scheme: "https", Host: u.Host, Path: "/"}
	frage := func(ohnePruefung bool) (int, error) {
		c := &http.Client{Timeout: frist, Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: ohnePruefung}, //nolint:gosec // bewusst, siehe oben
		}}
		req, _ := http.NewRequest(http.MethodGet, ziel.String(), nil)
		if user != "" {
			req.SetBasicAuth(user, pass)
		}
		res, err := c.Do(req)
		if err != nil {
			return 0, err
		}
		res.Body.Close()
		return res.StatusCode, nil
	}
	a := &anmeldeBefund{Dienst: b.Name, Zertifikat: "geprueft"}
	status, err := frage(false)
	if err != nil {
		a.Zertifikat = fehlerArt(err)
		if a.Zertifikat != "unbekannte-ca" && a.Zertifikat != "hostname" && a.Zertifikat != "zertifikat-ungueltig" {
			a.Zertifikat, a.Fehler = "fehler", a.Zertifikat
			return a
		}
		if status, err = frage(true); err != nil {
			a.Fehler = fehlerArt(err)
			return a
		}
	}
	a.Status = status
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
	for _, b := range alleBindungen() {
		if a := anmeldung(b); a != nil {
			roh, _ := json.Marshal(a)
			log.Printf("PROBE-TLS %s", roh)
		}
	}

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
