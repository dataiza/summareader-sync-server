package main

import (
	"crypto/tls"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/pocketbase/pocketbase/core"
)

// callConfig drives the config handlers the way callPairing drives the
// pairing ones. The config file is the one SUMMAREADER_CONFIG names, so no
// test touches a real data directory.
func callConfig(t *testing.T, handler func(*core.RequestEvent) error,
	method, token, body string) (*httptest.ResponseRecorder, error) {
	t.Helper()
	app, _ := newTestApp(t)
	request := httptest.NewRequest(method, "/operator/config", strings.NewReader(body))
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	request.TLS = &tls.ConnectionState{}
	recorder := httptest.NewRecorder()
	event := &core.RequestEvent{}
	event.App = app
	event.Request = request
	event.Response = recorder
	return recorder, handler(event)
}

// A config file in a temp dir, named by SUMMAREADER_CONFIG, with the operator
// token set so the routes answer.
func configFixture(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), configName)
	if content != "" {
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("SUMMAREADER_CONFIG", path)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	return path
}

func TestSettingSources(t *testing.T) {
	env := func(k string) string {
		if k == "SUMMAREADER_HTTP" {
			return "0.0.0.0:1"
		}
		return ""
	}
	got := settingSources([]string{"serve", "--public-url=https://a"}, env,
		map[string]any{"pair_idle_minutes": 5})
	for key, want := range map[string]string{
		"public_url":        "flag",
		"http":              "env",
		"pair_idle_minutes": "file",
		"name":              "default",
	} {
		if got[key] != want {
			t.Errorf("%s: source %q, want %q", key, got[key], want)
		}
	}
}

func TestConfigGetHidesTokens(t *testing.T) {
	configFixture(t, `{"operator_token":"sesame-secret","name":"Box"}`)
	recorder, err := callConfig(t, handleConfigGet, http.MethodGet, "op", "")
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("%v %d", err, recorder.Code)
	}
	if strings.Contains(recorder.Body.String(), "sesame-secret") {
		t.Fatal("the token left the server")
	}
	var answer struct {
		Settings []map[string]any `json:"settings"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &answer); err != nil {
		t.Fatal(err)
	}
	if len(answer.Settings) != 13 || answer.Settings[0]["key"] != "http" {
		t.Fatalf("settings: %v", answer.Settings)
	}
	for _, row := range answer.Settings {
		if row["key"] == "operator_token" && (row["set"] != true || row["value"] != nil) {
			t.Fatalf("operator_token row: %v", row)
		}
	}
}

func TestConfigPutSavesSafe(t *testing.T) {
	path := configFixture(t, `{"name":"Box","pair_idle_minutes":5}`)
	recorder, err := callConfig(t, handleConfigPut, http.MethodPut, "op",
		`{"http":"0.0.0.0:9000","pair_idle_minutes":30}`)
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("%v %d %s", err, recorder.Code, recorder.Body)
	}
	if !strings.Contains(recorder.Body.String(), `"restart":true`) {
		t.Fatalf("body: %s", recorder.Body)
	}
	raw, _ := os.ReadFile(path)
	var file map[string]any
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if file["http"] != "0.0.0.0:9000" || file["pair_idle_minutes"] != float64(30) || file["name"] != "Box" {
		t.Fatalf("file: %s", raw)
	}
}

// The page has no other way to clear a public address: an empty one, or
// null, removes the key, and the server falls back to its own.
func TestConfigPutClearsPublicURL(t *testing.T) {
	for _, body := range []string{`{"public_url":""}`, `{"public_url":null}`} {
		path := configFixture(t, `{"name":"Box","public_url":"https://x"}`)
		recorder, err := callConfig(t, handleConfigPut, http.MethodPut, "op", body)
		if err != nil || recorder.Code != http.StatusOK {
			t.Fatalf("%s: %v %d %s", body, err, recorder.Code, recorder.Body)
		}
		raw, _ := os.ReadFile(path)
		var file map[string]any
		if err := json.Unmarshal(raw, &file); err != nil {
			t.Fatal(err)
		}
		if _, ok := file["public_url"]; ok || file["name"] != "Box" {
			t.Fatalf("%s: file: %s", body, raw)
		}
	}
}

func TestConfigPutRefusesEnv(t *testing.T) {
	path := configFixture(t, `{"name":"Box"}`)
	t.Setenv("SUMMAREADER_PUBLIC_URL", "https://helm")
	before, _ := os.ReadFile(path)
	recorder, _ := callConfig(t, handleConfigPut, http.MethodPut, "op",
		`{"http":"0.0.0.0:9000","public_url":"https://x"}`)
	if recorder.Code != http.StatusConflict || !strings.Contains(recorder.Body.String(), `"key":"public_url"`) {
		t.Fatalf("%d %s", recorder.Code, recorder.Body)
	}
	after, _ := os.ReadFile(path)
	if string(before) != string(after) {
		t.Fatal("the file changed")
	}
}

func TestConfigPutRefusesUnsafe(t *testing.T) {
	path := configFixture(t, "")
	for _, body := range []string{`{"dir":"/x"}`, `{"operator_token":"x"}`} {
		recorder, _ := callConfig(t, handleConfigPut, http.MethodPut, "op", body)
		if recorder.Code != http.StatusConflict {
			t.Errorf("%s: %d", body, recorder.Code)
		}
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("a file was written")
	}
}

func TestConfigPutValidates(t *testing.T) {
	path := configFixture(t, "")
	for _, body := range []string{
		`{"http":"nope"}`, `{"http":"0.0.0.0:0"}`, `{"http":"0.0.0.0:70000"}`,
		`{"public_url":"ftp://x"}`, `{"public_url":"https://"}`,
		`{"pair_idle_minutes":0}`, `{"pair_idle_minutes":1441}`,
		`{"pair_idle_minutes":"5"}`,
	} {
		recorder, _ := callConfig(t, handleConfigPut, http.MethodPut, "op", body)
		if recorder.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", body, recorder.Code)
		}
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("a file was written")
	}
}

func TestConfigNeedsOperator(t *testing.T) {
	configFixture(t, "")
	for _, h := range []func(*core.RequestEvent) error{handleConfigGet, handleConfigPut} {
		_, err := callConfig(t, h, http.MethodGet, "", "{}")
		if apiStatus(err) != http.StatusUnauthorized {
			t.Errorf("status %d", apiStatus(err))
		}
	}
}
