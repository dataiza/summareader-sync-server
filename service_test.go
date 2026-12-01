package main

import (
	"bytes"
	"encoding/json"
	"encoding/xml"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strconv"
	"strings"
	"testing"
)

// runService runs `summareader-sync <args>` the way main does for `service`,
// and hands back what it printed.
func runService(t *testing.T, args ...string) (string, error) {
	t.Helper()
	root := serviceRoot()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&out)
	root.SetArgs(args)
	err := root.Execute()
	return out.String(), err
}

func TestServiceUserUnit(t *testing.T) {
	unit := renderUserUnit("/opt/s", "/c/x.json", "/c")
	for _, want := range []string{
		"ExecStart=/opt/s serve --config=/c/x.json\n",
		"Restart=on-failure\n",
		"WantedBy=default.target\n",
		"NoNewPrivileges=true\n",
		"PrivateTmp=true\n",
		"ProtectSystem=strict\n",
		"ReadWritePaths=/c\n",
	} {
		if !strings.Contains(unit, want) {
			t.Errorf("unit lacks %q:\n%s", want, unit)
		}
	}
	if strings.Contains(unit, "User=") {
		t.Errorf("a user unit names a user:\n%s", unit)
	}
	// The tokens are in the config file. A unit an older window wrote carried
	// them in Environment= lines, and installing over it must not keep any.
	if strings.Contains(unit, "Environment=") {
		t.Errorf("a user unit carries an environment:\n%s", unit)
	}
}

// The window keeps the library somewhere other than the config file's
// directory when somebody chose another folder; the server writes both.
func TestServiceUserUnitDataElsewhere(t *testing.T) {
	unit := renderUserUnit("/opt/s", "/c/x.json", "/d")
	if !strings.Contains(unit, "ReadWritePaths=/d /c\n") {
		t.Errorf("unit lacks both directories:\n%s", unit)
	}
}

func TestServiceUserUnitQuotesSpaces(t *testing.T) {
	unit := renderUserUnit("/opt/my s", "/c d/x%1.json", "/c d")
	for _, want := range []string{
		`ExecStart="/opt/my s" serve "--config=/c d/x%%1.json"` + "\n",
		`ReadWritePaths="/c d"` + "\n",
	} {
		if !strings.Contains(unit, want) {
			t.Errorf("unit lacks %q:\n%s", want, unit)
		}
	}
	// And what status reads back out of it is what went in.
	exe, config := serviceTarget(splitCommandLine(unitUnescape(execStart(unit))))
	if exe != "/opt/my s" || config != "/c d/x%1.json" {
		t.Errorf("read back %q %q", exe, config)
	}
}

func TestServiceSystemUnit(t *testing.T) {
	unit := renderSystemUnit("/usr/local/lib/summareader-sync/summareader-sync",
		"/var/lib/summareader-sync/summareader-sync.json", "/var/lib/summareader-sync")
	for _, want := range []string{
		"User=summareader-sync\n",
		"ReadWritePaths=/var/lib/summareader-sync\n",
		"WantedBy=multi-user.target\n",
		"ExecStart=/usr/local/lib/summareader-sync/summareader-sync serve " +
			"--config=/var/lib/summareader-sync/summareader-sync.json\n",
	} {
		if !strings.Contains(unit, want) {
			t.Errorf("unit lacks %q:\n%s", want, unit)
		}
	}
}

func TestServicePlist(t *testing.T) {
	text := renderPlist(serviceLabel, "/Apps/S & S/s", "/U/a b/x.json", true)

	// Well-formed XML first, before trusting anything read out of it.
	var any struct{}
	if err := xml.Unmarshal([]byte(text), &any); err != nil {
		t.Fatalf("not XML: %v\n%s", err, text)
	}
	values, err := plistValues(text)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/Apps/S & S/s", "serve", "--config=/U/a b/x.json"}
	if got := values["ProgramArguments"]; !reflect.DeepEqual(got, want) {
		t.Errorf("ProgramArguments = %#v", got)
	}
	if values["Label"] != serviceLabel {
		t.Errorf("Label = %#v", values["Label"])
	}
	if values["RunAtLoad"] != true || values["KeepAlive"] != true {
		t.Errorf("RunAtLoad %#v, KeepAlive %#v", values["RunAtLoad"], values["KeepAlive"])
	}
	if values["LimitLoadToSessionType"] != "Aqua" {
		t.Errorf("LimitLoadToSessionType = %#v", values["LimitLoadToSessionType"])
	}
}

// A daemon has no login session to be limited to, and launchd refuses to
// load one that asks for Aqua into the system domain.
func TestServiceDaemonPlist(t *testing.T) {
	text := renderPlist(serviceLabel, "/s", "/x.json", false)
	if strings.Contains(text, "LimitLoadToSessionType") {
		t.Errorf("a daemon is limited to a session:\n%s", text)
	}
	values, err := plistValues(text)
	if err != nil {
		t.Fatal(err)
	}
	if values["RunAtLoad"] != true || values["KeepAlive"] != true {
		t.Errorf("RunAtLoad %#v, KeepAlive %#v", values["RunAtLoad"], values["KeepAlive"])
	}
}

func TestServiceRunKeyCommand(t *testing.T) {
	got := runKeyCommand(`C:\Program Files\S\s.exe`, `C:\Users\a b\x.json`)
	want := `conhost.exe --headless "C:\Program Files\S\s.exe" serve --config="C:\Users\a b\x.json"`
	if got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
	// What the Run key holds reads back to the same pair.
	exe, config := serviceTarget(splitCommandLine(got))
	if exe != `C:\Program Files\S\s.exe` || config != `C:\Users\a b\x.json` {
		t.Errorf("read back %q %q", exe, config)
	}
}

func TestServiceServerProcessScript(t *testing.T) {
	got := serverProcessScript(`C:\O'Brien\s.exe`, `C:\D\x.json`)
	for _, want := range []string{
		`$exe = 'C:\O''Brien\s.exe'`,
		`$cfg = '--config="C:\D\x.json"'`,
		"$_.ExecutablePath -eq $exe",
		"$_.CommandLine.Contains($cfg)",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("script lacks %q:\n%s", want, got)
		}
	}
}

// Review Focus 2: an AppImage's mount is gone when it closes, and a service
// pointing into it fails at every login from then on.
func TestServiceRefusesAppImageMount(t *testing.T) {
	config := filepath.Join(t.TempDir(), "x.json")
	_, err := runService(t, "service", "install", "--user", "--http=127.0.0.1:9",
		"--exe", "/tmp/.mount_abc/usr/bin/summareader-sync", "--config", config)
	if err == nil || !strings.Contains(err.Error(), "pass --exe") {
		t.Fatalf("err = %v", err)
	}
	if _, err := os.Stat(config); !os.IsNotExist(err) {
		t.Errorf("the config file was written before the refusal: %v", err)
	}
}

// A macOS app opened where it was downloaded runs from a randomised
// read-only copy under AppTranslocation, which is gone after a reboot.
func TestServiceRefusesAppTranslocation(t *testing.T) {
	config := filepath.Join(t.TempDir(), "x.json")
	_, err := runService(t, "service", "install", "--user", "--http=127.0.0.1:9",
		"--exe", "/private/var/folders/x/AppTranslocation/ABC/d/SummaReader Sync.app/Contents/MacOS/summareader-sync",
		"--config", config)
	if err == nil || !strings.Contains(err.Error(), "Applications") {
		t.Fatalf("err = %v", err)
	}
	if _, err := os.Stat(config); !os.IsNotExist(err) {
		t.Errorf("the config file was written before the refusal: %v", err)
	}
}

// A user service and a system one both start, at login and at boot, and
// contend for the same port; installing one beside the other says so.
func TestOtherServiceWarning(t *testing.T) {
	if got := otherServiceWarning(true, serviceStatus{}); got != "" {
		t.Errorf("nothing else installed, yet: %q", got)
	}
	if got := otherServiceWarning(true, serviceStatus{Installed: true}); !strings.Contains(got, "service uninstall --user") {
		t.Errorf("system beside user: %q", got)
	}
	if got := otherServiceWarning(false, serviceStatus{Installed: true}); !strings.Contains(got, "service uninstall --system") {
		t.Errorf("user beside system: %q", got)
	}
}

func TestServiceNeedsUser(t *testing.T) {
	if _, err := runService(t, "service", "status"); err == nil {
		t.Fatal("status without --user ran")
	}
}

func TestServiceStatusNothingInstalled(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("reads the real registry")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	out, err := runService(t, "service", "status", "--user", "--json")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, `"installed":false`) || !strings.Contains(out, `"running":false`) {
		t.Errorf("status = %s", out)
	}
}

// Review: a data directory that does not exist yet fails every start of a
// unit whose ReadWritePaths= names it, while install says it worked.
func TestServicePrepareMakesDirectories(t *testing.T) {
	root := t.TempDir()
	config := filepath.Join(root, "conf", "x.json")
	data := filepath.Join(root, "lib")
	if err := saveConfig(config, map[string]any{"dir": data, "http": "0.0.0.0:1"}); err != nil {
		t.Fatal(err)
	}
	got, err := prepareInstall(config, "", defaultUserBind, "")
	if err != nil {
		t.Fatal(err)
	}
	if got.Dir != data {
		t.Errorf("data dir = %s", got.Dir)
	}
	if info, err := os.Stat(data); err != nil || !info.IsDir() {
		t.Errorf("data dir not made: %v", err)
	}
	cfg, _ := loadConfig(config)
	if cfg.HTTP != "0.0.0.0:1" {
		t.Errorf("the file's address was replaced: %q", cfg.HTTP)
	}
}

// The service has no SUMMAREADER_DIR, so the library it chose is written down.
func TestServicePrepareWritesEnvironmentDir(t *testing.T) {
	root := t.TempDir()
	data := filepath.Join(root, "lib")
	config := filepath.Join(data, configName)
	got, err := prepareInstall(config, "", defaultUserBind, data)
	if err != nil {
		t.Fatal(err)
	}
	cfg, _ := loadConfig(config)
	if got.Dir != data || cfg.Dir != data || cfg.HTTP != defaultUserBind {
		t.Errorf("data dir %s, file dir %q, http %q", got.Dir, cfg.Dir, cfg.HTTP)
	}
	if _, err := prepareInstall(config, "nope", defaultUserBind, data); err == nil {
		t.Error("a bad --http was accepted")
	}
}

// A server installed from a shell has nobody to have set a password for its
// web page, so install makes one; one already there is the one people have.
func TestServicePrepareWritesTokens(t *testing.T) {
	config := filepath.Join(t.TempDir(), configName)
	if err := saveConfig(config, map[string]any{"operator_token": "kept"}); err != nil {
		t.Fatal(err)
	}
	got, err := prepareInstall(config, "", defaultSystemBind, filepath.Dir(config))
	if err != nil {
		t.Fatal(err)
	}
	cfg, _ := loadConfig(config)
	if cfg.OperatorToken != "kept" || got.OperatorToken != "kept" {
		t.Errorf("operator token %q, returned %q", cfg.OperatorToken, got.OperatorToken)
	}
	if len(cfg.MetricsToken) < 40 || cfg.MetricsToken != got.MetricsToken {
		t.Errorf("metrics token %q, returned %q", cfg.MetricsToken, got.MetricsToken)
	}
	if cfg.HTTP != defaultSystemBind {
		t.Errorf("http = %q", cfg.HTTP)
	}
	if info, _ := os.Stat(config); info.Mode().Perm() != 0o600 {
		t.Errorf("config mode %v", info.Mode().Perm())
	}
}

// Ruling 5: a copy, and never over a library that is already there.
func TestServiceCopyFromRefusesExistingLibrary(t *testing.T) {
	from, to := t.TempDir(), t.TempDir()
	for _, name := range []string{"data.db", "tls-cert.pem"} {
		if err := os.WriteFile(filepath.Join(from, name), []byte("from"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(to, "data.db"), []byte("to"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := copyLibrary(from, to); err == nil {
		t.Fatal("copied over an existing library")
	}
	if raw, _ := os.ReadFile(filepath.Join(to, "data.db")); string(raw) != "to" {
		t.Errorf("data.db became %q", raw)
	}
	if _, err := os.Stat(filepath.Join(to, "tls-cert.pem")); !os.IsNotExist(err) {
		t.Errorf("something was copied: %v", err)
	}
}

func TestServiceCopyFrom(t *testing.T) {
	from, to := t.TempDir(), filepath.Join(t.TempDir(), "new")
	for name, body := range map[string]string{
		"data.db": "db", configName: "{}", "storage/a/b": "blob",
	} {
		path := filepath.Join(from, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := copyLibrary(from, to); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"data.db": "db", "storage/a/b": "blob"} {
		if raw, _ := os.ReadFile(filepath.Join(to, filepath.FromSlash(name))); string(raw) != want {
			t.Errorf("%s = %q", name, raw)
		}
	}
	// The service has its own config file, at its own place.
	if _, err := os.Stat(filepath.Join(to, configName)); !os.IsNotExist(err) {
		t.Errorf("the config file was copied: %v", err)
	}
}

// What the window reads back after an elevated install: three keys, and a
// file only its owner can read, since one of them is the page's password.
func TestServicePasswordOut(t *testing.T) {
	path := filepath.Join(t.TempDir(), "out.json")
	if err := os.WriteFile(path, []byte("stale"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Handed to whoever ran sudo, which here is the owner already: the
	// chown runs on the open file without failing.
	if runtime.GOOS != "windows" {
		t.Setenv("SUDO_UID", strconv.Itoa(os.Getuid()))
	}
	if err := writePasswordFile(path, "https://127.0.0.1:8099", "pw", "ab12"); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"address": "https://127.0.0.1:8099", "password": "pw", "fingerprint": "ab12"}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %v", got)
	}
	if runtime.GOOS != "windows" {
		if info, _ := os.Stat(path); info.Mode().Perm() != 0o600 {
			t.Errorf("mode %v", info.Mode().Perm())
		}
	}
}

func TestServiceSystemNeedsAdministrator(t *testing.T) {
	if isAdmin() {
		t.Skip("running as an administrator")
	}
	for _, what := range []string{"install", "uninstall", "start", "stop"} {
		_, err := runService(t, "service", what, "--system")
		if err == nil || err.Error() != adminMessage {
			t.Errorf("%s: err = %v", what, err)
		}
	}
}

func TestServiceUserOrSystem(t *testing.T) {
	if _, err := runService(t, "service", "status", "--user", "--system"); err == nil {
		t.Fatal("status with both --user and --system ran")
	}
}

func TestServiceAddress(t *testing.T) {
	for bind, want := range map[string]string{
		"0.0.0.0:8099":   "https://127.0.0.1:8099",
		":8099":          "https://127.0.0.1:8099",
		"[::]:8099":      "https://127.0.0.1:8099",
		"192.0.2.7:9":    "https://192.0.2.7:9",
		"127.0.0.1:8099": "https://127.0.0.1:8099",
	} {
		if got := serviceAddress(bind); got != want {
			t.Errorf("%s: got %s, want %s", bind, got, want)
		}
	}
}

// A directory somebody else made where the Windows service's will be is not
// taken over: not when it is a junction or a link, whose target would be
// checked and protected instead, nor when another account owns it, nor when
// its permissions are inherited, as on one an earlier install did not make.
func TestServiceExistingDirectory(t *testing.T) {
	security := func(owner string, trusted, protected bool) func() (string, bool, bool, error) {
		return func() (string, bool, bool, error) { return owner, trusted, protected, nil }
	}
	for _, c := range []struct {
		name               string
		trusted, protected bool
		refusal            string
	}{
		{"ours", true, true, ""},
		{"another owner", false, true, `PC\mallory`},
		{"inherited", true, false, "not made by this install"},
	} {
		err := existingDirectoryOK("d", fs.ModeDir|0o700, security(`PC\mallory`, c.trusted, c.protected))
		switch {
		case c.refusal == "" && err != nil:
			t.Errorf("%s: %v", c.name, err)
		case c.refusal != "" && (err == nil || !strings.Contains(err.Error(), c.refusal)):
			t.Errorf("%s: %v", c.name, err)
		}
	}
	asked := false
	other := func() (string, bool, bool, error) { asked = true; return "", true, true, nil }
	for _, mode := range []fs.FileMode{fs.ModeIrregular, fs.ModeSymlink, fs.ModeDir | fs.ModeSymlink, 0} {
		if err := existingDirectoryOK("d", mode, other); err == nil || !strings.Contains(err.Error(), "not a plain directory") {
			t.Errorf("%v: %v", mode, err)
		}
	}
	if asked {
		t.Error("the security of something that is not a plain directory was asked for")
	}
}
