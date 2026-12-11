// service-live-probe: ein Programm, drei Anwendungen. PROBE_SERVICE waehlt,
// welcher Dienst geprueft wird (postgresql, rabbitmq, opensearch). Die
// Pruefung laeuft beim Start und danach periodisch; jedes Ergebnis steht als
// eine Zeile "PROBE PASS|FAIL|NOT_CONFIGURED {json}" auf stdout (cf logs).
//
// Mit -once laeuft genau eine Pruefung ohne HTTP-Server; Exit 0 nur bei PASS.
//
// Endpunkte (nur GET):
//
//	/healthz  immer 200, solange der Prozess lebt (CF-Health-Check)
//	/readyz   200 nur bei aktuellem PASS, sonst 503
//	/status   letzter Zustand als JSON, ohne Ziele oder Zugangsdaten
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func main() {
	os.Exit(run(os.Args[1:], os.Getenv, os.Stdout))
}

func fatal(out io.Writer, detail string) int {
	b, _ := json.Marshal(map[string]string{
		"probe":    "service-live-probe",
		"outcome":  "FATAL",
		"category": string(CatConfigInvalid),
		"detail":   detail,
	})
	fmt.Fprintf(out, "PROBE FATAL %s\n", b)
	return 2
}

// usageText ist die einzige Hilfe-Ausgabe. Sie ist fest: in einer
// Kommandozeile kann ein Zugangsdatum stehen, also wird keine Eingabe je
// wiedergegeben.
const usageText = "Aufruf: service-live-probe [-once]\n" +
	"  -once  eine Pruefung, kein HTTP-Server; Exit 0 nur bei PASS\n" +
	"Konfiguration ueber Umgebungsvariablen (siehe README).\n"

// parseArgs prueft die Kommandozeile gegen eine feste Allowlist, BEVOR
// irgendein Parser sie sieht - das flag-Paket wird bewusst nicht benutzt, weil
// es unbekannte Flags, ungueltige Werte und Positionsargumente woertlich in
// Diagnosen schreibt. Erlaubt sind nur:
//
//	-once / --once [=<bool>]   (Werte wie strconv.ParseBool)
//	-h / -help / --h / --help  (mit oder ohne =Wert; Wert wird ignoriert)
//	--                         (nur als letztes Argument)
//
// Die Reihenfolge entspricht flag: Hilfe endet sofort, das erste unbekannte
// Flag ergibt invalid_arguments, das erste Nicht-Flag unexpected_arguments.
// detail ist "" oder eine Konstante - nie ein Teil der Eingabe.
func parseArgs(args []string) (once, help bool, detail string) {
	for i, a := range args {
		if a == "--" {
			if i+1 < len(args) {
				return false, false, "unexpected_arguments"
			}
			return once, false, ""
		}
		if len(a) < 2 || a[0] != '-' {
			return false, false, "unexpected_arguments"
		}
		name := a[1:]
		if name[0] == '-' {
			name = name[1:]
		}
		if name == "" || name[0] == '-' || name[0] == '=' {
			return false, false, "invalid_arguments"
		}
		name, value, hasValue := strings.Cut(name, "=")
		switch name {
		case "h", "help":
			return once, true, ""
		case "once":
			if !hasValue {
				once = true
				continue
			}
			b, err := strconv.ParseBool(value)
			if err != nil {
				return false, false, "invalid_arguments"
			}
			once = b
		default:
			return false, false, "invalid_arguments"
		}
	}
	return once, false, ""
}

func run(args []string, getenv func(string) string, out io.Writer) int {
	once, help, detail := parseArgs(args)
	if detail != "" {
		return fatal(out, detail)
	}
	if help {
		_, _ = io.WriteString(out, usageText)
		return 0
	}

	// Ohne gueltigen Dienst oder lesbare Zeiten gibt es nichts Sinnvolles zu
	// tun: hier endet der Prozess. Alles Dienstbezogene (Bindung, CA, Schalter)
	// wird dagegen periodisch als Zustand gemeldet.
	service := getenv(envService)
	if !services[service] {
		return fatal(out, "invalid_service="+envService)
	}
	interval, timeout, notes, err := parseTiming(getenv)
	if err != nil {
		return fatal(out, "invalid_timing")
	}
	_, caSource, _ := loadCAOverride(getenv)

	r := NewRunner(service, buildCheck(service, getenv), interval, timeout, out, time.Now)
	start, _ := json.Marshal(map[string]any{
		"probe":       "service-live-probe",
		"service":     service,
		"outcome":     "START",
		"once":        once,
		"interval_s":  interval.Seconds(),
		"timeout_s":   timeout.Seconds(),
		"ca_override": caSource,
		"notes":       notes,
	})
	fmt.Fprintf(out, "PROBE START %s\n", start)

	if once {
		if snap, _ := r.RunOnce(context.Background()); snap.State == StatePass {
			return 0
		}
		return 1
	}

	port := getenv("PORT")
	if port == "" {
		port = "8080"
	}
	if !validPort(port) {
		return fatal(out, "invalid_port")
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	srv := &http.Server{
		Addr:              net.JoinHostPort("", port),
		Handler:           r.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	go r.Loop(ctx)
	go func() {
		<-ctx.Done()
		sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(sctx)
	}()
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return fatal(out, "listen_failed")
	}
	return 0
}
