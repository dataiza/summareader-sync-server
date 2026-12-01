package main

import (
	"encoding/json"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"

	"github.com/pocketbase/pocketbase/core"
)

// One row per setting the page shows, in the order it shows them. The flag is
// the spelling main.go registers, empty where there is none; the environment
// name is the one resolveConfig reads.
var configRows = []struct{ key, flag, env string }{
	{"http", "--http", "SUMMAREADER_HTTP"},
	{"public_url", "--public-url", "SUMMAREADER_PUBLIC_URL"},
	{"pair_idle_minutes", "", "SUMMAREADER_PAIR_IDLE_MINUTES"},
	{"name", "--name", "SUMMAREADER_NAME"},
	{"dir", "--dir", "SUMMAREADER_DIR"},
	{"operator_token", "", "SUMMAREADER_OPERATOR_TOKEN"},
	{"metrics_token", "", "SUMMAREADER_METRICS_TOKEN"},
	{"tls_cert", "--tls-cert", "SUMMAREADER_TLS_CERT"},
	{"tls_key", "--tls-key", "SUMMAREADER_TLS_KEY"},
	{"insecure_http", "--insecure-http", "SUMMAREADER_INSECURE_HTTP"},
	{"no_announce", "--no-announce", "SUMMAREADER_NO_ANNOUNCE"},
	{"announce_ip", "--announce-ip", "SUMMAREADER_ANNOUNCE_IP"},
	{"hold_seconds", "", "SUMMAREADER_HOLD"},
}

// The page changes these three and nothing else. Tokens, the data directory
// and TLS are read-only there whatever their source: a wrong value locks the
// operator out of the page that would correct it.
var editableKeys = map[string]bool{"http": true, "public_url": true, "pair_idle_minutes": true}

// settingSources says which layer decided each setting, by the same
// precedence resolveConfig applies: flag, environment, file, default.
func settingSources(args []string, getenv env, file map[string]any) map[string]string {
	out := map[string]string{}
	for _, row := range configRows {
		_, inFile := file[row.key]
		switch {
		case row.flag != "" && hasArg(args, row.flag):
			out[row.key] = "flag"
		case strings.TrimSpace(getenv(row.env)) != "":
			out[row.key] = "env"
		case inFile:
			out[row.key] = "file"
		default:
			out[row.key] = "default"
		}
	}
	return out
}

// readConfigFile is the file as a map, as saveConfig sees it, so that "is this
// key in the file" is not limited to the keys Config can name.
func readConfigFile(path string) (map[string]any, error) {
	file := map[string]any{}
	raw, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return file, nil
	}
	if err != nil {
		return nil, err
	}
	return file, json.Unmarshal(raw, &file)
}

// What this process runs with, which is not always what the file says: a flag
// or the environment may have overridden it, and settings holds only the
// resolved defaults.
func runningValue(e *core.RequestEvent, key string) any {
	switch key {
	case "http":
		if v := argValue(os.Args, "--http"); v != "" {
			return v
		}
		if settings.HTTP != "" {
			return settings.HTTP
		}
		return "127.0.0.1:8090" // PocketBase's own default for serve
	case "public_url":
		return publicURL
	case "pair_idle_minutes":
		return pairIdleMinutes()
	case "name":
		return settings.Name
	case "dir":
		return e.App.DataDir()
	case "tls_cert":
		return tlsCert
	case "tls_key":
		return tlsKey
	case "insecure_http":
		return insecureHTTP
	case "no_announce":
		return noAnnounce
	case "announce_ip":
		return announceIP
	case "hold_seconds":
		return int(holdFor(settings.HoldSeconds).Seconds())
	}
	return nil
}

func configGate(e *core.RequestEvent) (string, error) {
	noStore(e)
	if plainHTTP(e) {
		return "", e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return "", err
	}
	path := configPath(os.Args, os.Getenv)
	if path == "" {
		return "", e.JSON(http.StatusServiceUnavailable, map[string]string{
			"error": "there is no place to keep a config file",
		})
	}
	return path, nil
}

func handleConfigGet(e *core.RequestEvent) error {
	path, err := configGate(e)
	if path == "" {
		return err
	}
	file, err := readConfigFile(path)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "the config file cannot be read"})
	}
	sources := settingSources(os.Args, os.Getenv, file)
	rows := make([]map[string]any, 0, len(configRows))
	for _, row := range configRows {
		source := sources[row.key]
		out := map[string]any{"key": row.key, "source": source,
			"editable": editableKeys[row.key] && (source == "default" || source == "file")}
		if row.key == "operator_token" || row.key == "metrics_token" {
			// Never the value: this answer is read by a browser.
			out["value"] = nil
			if row.key == "operator_token" {
				out["set"] = operatorToken() != ""
			} else {
				out["set"] = strings.TrimSpace(os.Getenv(row.env)) != "" ||
					strings.TrimSpace(settings.MetricsToken) != ""
			}
		} else {
			out["value"] = runningValue(e, row.key)
		}
		rows = append(rows, out)
	}
	return e.JSON(http.StatusOK, map[string]any{"path": path, "settings": rows})
}

func configRefusal(e *core.RequestEvent, status int, key, why string) error {
	return e.JSON(status, map[string]string{"error": why, "key": key})
}

// validConfigValue returns the value to store, or why it is refused. A nil
// value to store removes the key.
func validConfigValue(key string, v any) (any, string) {
	switch key {
	case "http":
		s, _ := v.(string)
		_, port, err := net.SplitHostPort(s)
		n, perr := strconv.Atoi(port)
		if err != nil || perr != nil || n < 1 || n > 65535 {
			return nil, "http must be host:port with a port from 1 to 65535"
		}
		return s, ""
	case "public_url":
		// Empty or null clears it, the one way the page has to: the server
		// then works out its own address again.
		if v == nil || v == "" {
			return nil, ""
		}
		s, _ := v.(string)
		u, err := url.Parse(s)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return nil, "public_url must be an http or https address with a host"
		}
		return s, ""
	default: // pair_idle_minutes
		n, ok := v.(float64)
		if !ok || n != float64(int(n)) || n < 1 || n > 1440 {
			return nil, "pair_idle_minutes must be a whole number from 1 to 1440"
		}
		return int(n), ""
	}
}

func handleConfigPut(e *core.RequestEvent) error {
	path, err := configGate(e)
	if path == "" {
		return err
	}
	var body map[string]any
	if err := json.NewDecoder(e.Request.Body).Decode(&body); err != nil || len(body) == 0 {
		return configRefusal(e, http.StatusBadRequest, "", "expected a JSON object of settings")
	}
	file, err := readConfigFile(path)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "the config file cannot be read"})
	}
	sources := settingSources(os.Args, os.Getenv, file)
	keys := make([]string, 0, len(body))
	for k := range body {
		keys = append(keys, k)
	}
	sort.Strings(keys)

	// Every refusal before any write, so a rejected request leaves the file
	// as it was byte for byte.
	for _, k := range keys {
		if !editableKeys[k] {
			return configRefusal(e, http.StatusConflict, k, k+" cannot be changed from here")
		}
		if s := sources[k]; s == "env" || s == "flag" {
			return configRefusal(e, http.StatusConflict, k, k+" is set by the "+s+" and is read-only here")
		}
	}
	updates := map[string]any{}
	for _, k := range keys {
		v, why := validConfigValue(k, body[k])
		if why != "" {
			return configRefusal(e, http.StatusBadRequest, k, why)
		}
		updates[k] = v
	}
	if err := saveConfig(path, updates); err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not save"})
	}
	return e.JSON(http.StatusOK, map[string]any{"saved": keys, "restart": true})
}
