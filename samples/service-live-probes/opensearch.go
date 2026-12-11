package main

// OpenSearch: authentifiziertes HTTPS mit Standard-Zertifikatspruefung, zwei
// echte Lesezugriffe (GET / und GET /_cluster/health), keine Schreibzugriffe,
// keine Weiterleitungen, kein Proxy. Cluster-Status:
//   green  -> PASS
//   yellow -> FAIL, ausser PROBE_OPENSEARCH_ACCEPT_YELLOW=true
//   red    -> FAIL
//   sonst  -> FAIL (unexpected_result)

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const maxBody = 1 << 20

type osTarget struct {
	base       url.URL
	user, pass string
}

// opensearchTargetFrom verlangt `uri` mit https. Zugangsdaten aus `username`
// und `password`, aus der userinfo der URI oder aus beiden; stehen beide da,
// muessen sie uebereinstimmen, sonst ist das mehrdeutig und scheitert.
func opensearchTargetFrom(creds map[string]any) (osTarget, error) {
	var t osTarget
	raw, ok, err := credString(creds, "uri")
	if err != nil {
		return t, err
	}
	if !ok {
		return t, fail(CatConfigInvalid, "missing_field=uri", nil)
	}
	u, perr := url.Parse(raw)
	if perr != nil {
		return t, fail(CatConfigInvalid, "malformed_uri", nil)
	}
	if u.Scheme != "https" {
		return t, fail(CatConfigInvalid, "uri_not_https", nil)
	}
	if u.Hostname() == "" {
		return t, fail(CatConfigInvalid, "missing_uri_part=host", nil)
	}
	if p := u.Port(); p != "" && !validPort(p) {
		return t, fail(CatConfigInvalid, "missing_uri_part=port", nil)
	}

	fUser, hasUser, err := credString(creds, "username")
	if err != nil {
		return t, err
	}
	fPass, hasPass, err := credString(creds, "password")
	if err != nil {
		return t, err
	}
	// Der Broker liefert fuer OpenSearch beides: username/password als Felder
	// und dieselben Werte als userinfo in der uri. Das ist eindeutig, solange
	// beide Quellen uebereinstimmen; nur ein Widerspruch ist mehrdeutig - dann
	// waere unklar, mit welchen Zugangsdaten die Probe sich anmeldet.
	switch {
	case u.User != nil && (hasUser || hasPass):
		uPass, _ := u.User.Password()
		if !hasUser || !hasPass || fUser != u.User.Username() || fPass != uPass {
			return t, fail(CatConfigInvalid, "credentials_ambiguous", nil)
		}
		t.user, t.pass = fUser, fPass
	case u.User != nil:
		t.user = u.User.Username()
		t.pass, _ = u.User.Password()
	default:
		t.user, t.pass = fUser, fPass
	}
	if t.user == "" || t.pass == "" {
		return t, fail(CatConfigInvalid, "missing_field=credentials", nil)
	}

	u.User, u.RawQuery, u.ForceQuery, u.Fragment, u.RawFragment = nil, "", false, "", ""
	t.base = *u
	return t, nil
}

func opensearchCheck(t osTarget, roots *x509.CertPool, acceptYellow bool) CheckFunc {
	return func(ctx context.Context) (string, error) {
		tr := &http.Transport{
			Proxy:                  nil,
			TLSClientConfig:        newTLSConfig(t.base.Hostname(), roots),
			ForceAttemptHTTP2:      true,
			TLSHandshakeTimeout:    10 * time.Second,
			MaxResponseHeaderBytes: 64 << 10,
		}
		defer tr.CloseIdleConnections()
		client := &http.Client{
			Transport: tr,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}

		var root struct {
			Version struct {
				Number string `json:"number"`
			} `json:"version"`
		}
		if err := osGet(ctx, client, t, "/", "root", &root); err != nil {
			return "", err
		}
		if root.Version.Number == "" {
			return "", fail(CatUnexpected, "root:no_version", nil)
		}

		var health struct {
			Status string `json:"status"`
		}
		if err := osGet(ctx, client, t, "/_cluster/health", "health", &health); err != nil {
			return "", err
		}
		switch health.Status {
		case "green":
			return "cluster_status=green", nil
		case "yellow":
			if acceptYellow {
				return "cluster_status=yellow", nil
			}
			return "", fail(CatClusterUnhealthy, "cluster_status=yellow", nil)
		case "red":
			return "", fail(CatClusterUnhealthy, "cluster_status=red", nil)
		}
		return "", fail(CatUnexpected, "cluster_status=unknown", nil)
	}
}

// osGet: ein GET, Statuscode auswerten, hoechstens maxBody Bytes JSON lesen.
// Der Antwortkoerper wird nie ausgegeben.
func osGet(ctx context.Context, client *http.Client, t osTarget, path, step string, into any) error {
	u := t.base
	u.Path = strings.TrimRight(u.Path, "/") + path
	u.RawPath = ""
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return fail(CatConfigInvalid, step+":request", nil)
	}
	req.SetBasicAuth(t.user, t.pass)
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return sanitize(err) // *url.Error enthaelt die Ziel-URL - nie roh zurueckgeben
	}
	defer resp.Body.Close()
	defer func() { _, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxBody)) }()

	switch code := resp.StatusCode; {
	case code == http.StatusUnauthorized || code == http.StatusForbidden:
		return fail(CatAuth, step+":http_"+strconv.Itoa(code), nil)
	case code >= 300 && code < 400:
		return fail(CatUnexpected, step+":redirect_not_followed", nil)
	case code != http.StatusOK:
		return fail(CatUnexpected, step+":http_"+strconv.Itoa(code), nil)
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, maxBody)).Decode(into); err != nil {
		return fail(CatUnexpected, step+":invalid_json", nil)
	}
	return nil
}
