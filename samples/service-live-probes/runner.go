package main

// Der Runner fuehrt die Pruefung beim Start und danach periodisch aus, haelt
// das letzte Ergebnis im Speicher und stellt es lesend ueber HTTP bereit.
// Es gibt keinen Endpunkt, der eine Pruefung ausloest oder etwas veraendert.

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"
)

type CheckFunc func(ctx context.Context) (detail string, err error)

const (
	StatePending       = "PENDING"
	StatePass          = "PASS"
	StateFail          = "FAIL"
	StateNotConfigured = "NOT_CONFIGURED"
)

type Snapshot struct {
	State               string
	Category            Category
	Detail              string
	CheckedAt           time.Time
	LastSuccessAt       time.Time
	Duration            time.Duration
	Checks              uint64
	ConsecutiveFailures uint64
	SkippedOverlaps     uint64

	// checkedMono ist derselbe Zeitpunkt wie CheckedAt, aber unveraendert aus
	// r.now() - mit time.Now also samt monotoner Ablesung (UTC() entfernt
	// sie). Nur daraus wird das Alter fuer /readyz berechnet.
	checkedMono time.Time
}

type Runner struct {
	service  string
	check    CheckFunc
	interval time.Duration
	timeout  time.Duration
	now      func() time.Time

	// inflight ist gehalten, solange eine Pruefung laeuft - auch dann noch,
	// wenn ihre Frist abgelaufen ist und der Runner das Ergebnis schon als
	// timeout verbucht hat. So kann sich nie eine zweite daneben starten.
	inflight sync.Mutex

	mu   sync.Mutex
	snap Snapshot

	outMu sync.Mutex
	out   io.Writer

	// afterReceive ist nur fuer Tests: laeuft nach dem Empfang des
	// Ergebnisses und vor seiner Verbuchung (macht Wettlaeufe mit der Frist
	// deterministisch pruefbar). In Produktion nil.
	afterReceive func(ctx context.Context)
}

func NewRunner(service string, check CheckFunc, interval, timeout time.Duration, out io.Writer, now func() time.Time) *Runner {
	return &Runner{
		service:  service,
		check:    check,
		interval: interval,
		timeout:  timeout,
		now:      now,
		out:      out,
		snap:     Snapshot{State: StatePending, Category: CatPending},
	}
}

// StaleAfter: so alt darf das letzte PASS hoechstens sein, damit /readyz 200
// meldet. Zwei Intervalle plus Frist - ein einzelner verspaeteter Lauf macht
// die Anwendung nicht unbereit, ein ausgefallener Zyklus schon.
func (r *Runner) StaleAfter() time.Duration { return 2*r.interval + r.timeout }

func (r *Runner) Snapshot() Snapshot {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.snap
}

// RunOnce fuehrt genau eine Pruefung aus, begrenzt auf r.timeout. Laeuft
// noch eine vorherige (weil sie ihre Frist ignoriert hat), wird nichts
// gestartet und ran == false zurueckgegeben.
func (r *Runner) RunOnce(parent context.Context) (snap Snapshot, ran bool) {
	if !r.inflight.TryLock() {
		r.mu.Lock()
		r.snap.SkippedOverlaps++
		s := r.snap
		r.mu.Unlock()
		logged := s
		logged.Category, logged.Duration = "skipped", 0
		r.emit("SKIP", logged, "previous_check_still_running")
		return s, false
	}

	// start vor dem Kontext: die monoton gemessene Dauer ist damit nie
	// kuerzer als das Alter der Frist.
	start := time.Now()
	ctx, cancel := context.WithTimeout(parent, r.timeout)
	defer cancel()

	type result struct {
		detail string
		err    error
	}
	done := make(chan result, 1)
	go func() {
		var res result
		func() {
			defer func() {
				if p := recover(); p != nil {
					res = result{err: fail(CatInternal, "panic", nil)}
				}
			}()
			res.detail, res.err = r.check(ctx)
		}()
		r.inflight.Unlock()
		done <- res
	}()

	var res result
	select {
	case res = <-done:
	case <-ctx.Done():
		res = result{err: ctx.Err()}
	}
	if r.afterReceive != nil {
		r.afterReceive(ctx)
	}
	// Liefen Ergebnis und Fristablauf (oder Abbruch) gleichzeitig ein, waehlt
	// select zufaellig. Deshalb wird NACH dem Empfang noch einmal geprueft:
	// Kontext und monoton gemessene Dauer. Ein spaetes Ergebnis ist nie PASS.
	elapsed := time.Since(start)
	late := checkWasLate(ctx.Err(), elapsed, r.timeout)
	mono := r.now()
	now := mono.UTC()

	r.mu.Lock()
	s := &r.snap
	s.Checks++
	s.CheckedAt = now
	s.checkedMono = mono
	s.Duration = elapsed
	if res.err == nil && !late {
		s.State, s.Category, s.Detail = StatePass, CatOK, res.detail
		s.LastSuccessAt = now
		s.ConsecutiveFailures = 0
	} else {
		cat, detail := classify(res.err)
		// Ist die Frist abgelaufen, ist das die Ursache - was der Treiber
		// danach meldet (geschlossene Verbindung o.ae.), ist Folge.
		if late {
			cat, detail = CatTimeout, ""
		}
		s.State = StateFail
		if cat == CatNotConfigured {
			s.State = StateNotConfigured
		}
		s.Category, s.Detail = cat, detail
		s.ConsecutiveFailures++
	}
	out := *s
	r.mu.Unlock()

	r.emit(out.State, out, "")
	return out, true
}

// checkWasLate: ein Ergebnis zaehlt nur, wenn der Kontext weder abgelaufen
// noch abgebrochen ist UND die monoton gemessene Dauer unter der Frist liegt.
// Die zweite Bedingung greift auch dann, wenn der Kontext den Ablauf noch
// nicht gemeldet hat.
func checkWasLate(ctxErr error, elapsed, timeout time.Duration) bool {
	return ctxErr != nil || elapsed >= timeout
}

// Loop prueft sofort und dann im Intervall. RunOnce ist synchron; Ticks, die
// waehrend einer Pruefung faellig werden, verwirft der Ticker.
func (r *Runner) Loop(ctx context.Context) {
	r.RunOnce(ctx)
	t := time.NewTicker(r.interval)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			r.RunOnce(ctx)
		}
	}
}

type logLine struct {
	Probe       string `json:"probe"`
	Service     string `json:"service"`
	Outcome     string `json:"outcome"`
	Category    string `json:"category"`
	Detail      string `json:"detail,omitempty"`
	DurationMS  int64  `json:"duration_ms"`
	Check       uint64 `json:"check"`
	Time        string `json:"time"`
	LastSuccess string `json:"last_success,omitempty"`
}

// emit schreibt eine Zeile "PROBE <OUTCOME> {json}" nach stdout - sichtbar in
// `cf logs` und mit grep 'PROBE FAIL' leicht zu finden.
func (r *Runner) emit(outcome string, s Snapshot, detail string) {
	l := logLine{
		Probe:      "service-live-probe",
		Service:    r.service,
		Outcome:    outcome,
		Category:   string(s.Category),
		Detail:     s.Detail,
		DurationMS: s.Duration.Milliseconds(),
		Check:      s.Checks,
		Time:       r.now().UTC().Format(time.RFC3339Nano),
	}
	if detail != "" {
		l.Detail = detail
	}
	if !s.LastSuccessAt.IsZero() {
		l.LastSuccess = s.LastSuccessAt.Format(time.RFC3339Nano)
	}
	b, _ := json.Marshal(l)
	r.outMu.Lock()
	defer r.outMu.Unlock()
	fmt.Fprintf(r.out, "PROBE %s %s\n", outcome, b)
}

type statusView struct {
	Service             string     `json:"service"`
	State               string     `json:"state"`
	Ready               bool       `json:"ready"`
	Category            string     `json:"category"`
	Detail              string     `json:"detail,omitempty"`
	CheckedAt           *time.Time `json:"checked_at,omitempty"`
	LastSuccessAt       *time.Time `json:"last_success_at,omitempty"`
	DurationMS          int64      `json:"duration_ms"`
	ChecksTotal         uint64     `json:"checks_total"`
	ConsecutiveFailures uint64     `json:"consecutive_failures"`
	SkippedOverlaps     uint64     `json:"skipped_overlaps"`
	IntervalSeconds     float64    `json:"interval_s"`
	TimeoutSeconds      float64    `json:"timeout_s"`
	StaleAfterSeconds   float64    `json:"stale_after_s"`
}

// ready: letzte Pruefung PASS und ihr Alter in [0, StaleAfter]. Mit der
// echten Uhr rechnet Sub monoton (beide Zeitpunkte tragen die Ablesung), ein
// Verstellen der Wanduhr aendert das Alter also nicht. Ein negatives Alter
// (Uhr ohne monotone Ablesung zurueckgestellt) gilt als nicht bereit.
func (r *Runner) ready(s Snapshot) bool {
	if s.State != StatePass || s.checkedMono.IsZero() {
		return false
	}
	age := r.now().Sub(s.checkedMono)
	return age >= 0 && age <= r.StaleAfter()
}

func optTime(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

// Handler: nur GET (und damit HEAD). Andere Methoden beantwortet der Mux mit
// 405, unbekannte Pfade mit 404.
func (r *Runner) Handler() http.Handler {
	mux := http.NewServeMux()
	// Prozess-Lebendigkeit, unabhaengig vom Dienst - wie bei db-probe: eine
	// Probe, die an ihrem Messgegenstand stirbt, misst nichts.
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		_, _ = io.WriteString(w, "ok\n")
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) {
		s := r.Snapshot()
		code := http.StatusServiceUnavailable
		if r.ready(s) {
			code = http.StatusOK
		}
		writeJSON(w, code, map[string]any{"ready": code == http.StatusOK, "state": s.State})
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, _ *http.Request) {
		s := r.Snapshot()
		writeJSON(w, http.StatusOK, statusView{
			Service:             r.service,
			State:               s.State,
			Ready:               r.ready(s),
			Category:            string(s.Category),
			Detail:              s.Detail,
			CheckedAt:           optTime(s.CheckedAt),
			LastSuccessAt:       optTime(s.LastSuccessAt),
			DurationMS:          s.Duration.Milliseconds(),
			ChecksTotal:         s.Checks,
			ConsecutiveFailures: s.ConsecutiveFailures,
			SkippedOverlaps:     s.SkippedOverlaps,
			IntervalSeconds:     r.interval.Seconds(),
			TimeoutSeconds:      r.timeout.Seconds(),
			StaleAfterSeconds:   r.StaleAfter().Seconds(),
		})
	})
	return mux
}
