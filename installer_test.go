package main

import (
	"os"
	"strings"
	"testing"
)

// The installer is only built on a Windows runner, so what can go wrong
// before a tag is checked here: the uninstall lines that keep a service from
// pointing at a deleted file, and the version coming from version.go.
func TestWindowsInstallerScript(t *testing.T) {
	b, err := os.ReadFile("dist/windows/summareader-sync.iss")
	if err != nil {
		t.Fatal(err)
	}
	iss := string(b)
	for _, want := range []string{
		"AppId={{8F3B6C1E-52D4-4A7B-9E0A-6D2C41B7A5F3}",
		`DefaultDirName={autopf}\SummaReader Sync`,
		"PrivilegesRequiredOverridesAllowed=dialog",
		"AppVersion={#AppVersion}",
		`Parameters: "service uninstall --user"; Flags: runhidden; RunOnceId: "ServiceUninstallUser"`,
		`Parameters: "service uninstall --system"; Flags: runhidden; RunOnceId: "ServiceUninstallSystem"`,
		// An upgrade over a running user service brings it back.
		`Parameters: "service start --user"; Flags: runhidden runasoriginaluser`,
	} {
		if !strings.Contains(iss, want) {
			t.Errorf("summareader-sync.iss lacks %q", want)
		}
	}

	s, err := os.ReadFile("scripts/package-release.sh")
	if err != nil {
		t.Fatal(err)
	}
	// The version is read from version.go once, and handed to the compiler.
	for _, want := range []string{`' version.go)"`, `"/DAppVersion=$version"`, "dist/windows/summareader-sync.iss"} {
		if !strings.Contains(string(s), want) {
			t.Errorf("package-release.sh lacks %q", want)
		}
	}
}
