package main

import (
	"bytes"
	"encoding/xml"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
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
	got, err := prepareUserInstall(config, "", func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	if got != data {
		t.Errorf("data dir = %s", got)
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
	getenv := func(k string) string {
		if k == "SUMMAREADER_DIR" {
			return data
		}
		return ""
	}
	got, err := prepareUserInstall(config, "", getenv)
	if err != nil {
		t.Fatal(err)
	}
	cfg, _ := loadConfig(config)
	if got != data || cfg.Dir != data || cfg.HTTP != defaultUserBind {
		t.Errorf("data dir %s, file dir %q, http %q", got, cfg.Dir, cfg.HTTP)
	}
	if _, err := prepareUserInstall(config, "nope", getenv); err == nil {
		t.Error("a bad --http was accepted")
	}
}
