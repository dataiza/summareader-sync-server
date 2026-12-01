package main

import (
	"encoding/xml"
	"fmt"
	"io"
	"path/filepath"
	"strings"
)

// What each system's service manager is handed, as pure functions of the
// paths. No build tags here: Linux CI tests the macOS and Windows output too,
// which is the only testing those get before somebody's login does it.

// renderUserUnit is the systemd user unit, at the path and in the shape the
// window wrote before this command existed, so swapping one writer for the
// other changes nothing that is installed.
func renderUserUnit(exe, config, dataDir string) string {
	return renderUnit(exe, config, dataDir, "", "default.target")
}

// renderSystemUnit is the same unit run from boot by its own account.
func renderSystemUnit(exe, config, dataDir string) string {
	return renderUnit(exe, config, dataDir, "summareader-sync", "multi-user.target")
}

func renderUnit(exe, config, dataDir, user, wantedBy string) string {
	var b strings.Builder
	b.WriteString(`[Unit]
# Written by "summareader-sync service install"; "service uninstall" removes it
# again. Installing again overwrites it.
Description=SummaReader sync server
Documentation=https://github.com/dataiza/summareader-sync-server
After=network-online.target
Wants=network-online.target

[Service]
`)
	if user != "" {
		fmt.Fprintf(&b, "User=%s\n", user)
	}
	fmt.Fprintf(&b, "ExecStart=%s serve %s\n",
		unitExecWord(exe), unitExecWord("--config="+config))
	b.WriteString(`Restart=on-failure
RestartSec=5

# The database is the only thing it writes, and the config file, which the web
# page saves settings to. Everything else being read-only costs nothing here.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
`)
	paths := unitWord(dataDir)
	if configDir := filepath.Dir(config); configDir != dataDir {
		paths += " " + unitWord(configDir)
	}
	fmt.Fprintf(&b, "ReadWritePaths=%s\n", paths)
	fmt.Fprintf(&b, "\n[Install]\nWantedBy=%s\n", wantedBy)
	return b.String()
}

// unitWord is one path as systemd reads it back: % doubled, because systemd
// expands specifiers in both places it is used, and quoted when it would
// otherwise be split or unescaped.
func unitWord(s string) string {
	s = strings.ReplaceAll(s, "%", "%%")
	if !strings.ContainsAny(s, " \t\"'\\;") {
		return s
	}
	s = strings.ReplaceAll(s, `\`, `\\`)
	return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
}

// unitExecWord adds what only ExecStart= does to a word: $ expands a variable.
func unitExecWord(s string) string {
	return unitWord(strings.ReplaceAll(s, "$", "$$"))
}

// unitUnescape undoes the doubling unitWord and unitExecWord do. Quotes are
// splitCommandLine's business.
func unitUnescape(s string) string {
	return strings.NewReplacer("%%", "%", "$$", "$").Replace(s)
}

// execStart is the command a unit's text runs, or empty when it has none.
func execStart(unit string) string {
	for _, line := range strings.Split(unit, "\n") {
		if rest, ok := strings.CutPrefix(line, "ExecStart="); ok {
			return rest
		}
	}
	return ""
}

// renderPlist is a launchd job. A user's agent is limited to their login
// session; a daemon (user false) is not, having no session to belong to.
func renderPlist(label, exe, config string, user bool) string {
	var b strings.Builder
	str := func(indent, s string) {
		b.WriteString(indent + "<string>")
		xml.EscapeText(&b, []byte(s))
		b.WriteString("</string>\n")
	}
	b.WriteString(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
`)
	str("\t", label)
	b.WriteString("\t<key>ProgramArguments</key>\n\t<array>\n")
	for _, arg := range []string{exe, "serve", "--config=" + config} {
		str("\t\t", arg)
	}
	b.WriteString("\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n\t<key>KeepAlive</key>\n\t<true/>\n")
	if user {
		b.WriteString("\t<key>LimitLoadToSessionType</key>\n")
		str("\t", "Aqua")
	}
	b.WriteString("</dict>\n</plist>\n")
	return b.String()
}

// plistValues reads the top-level dict of a plist this file wrote: strings,
// booleans and arrays of strings, which is all renderPlist uses.
func plistValues(text string) (map[string]any, error) {
	d := xml.NewDecoder(strings.NewReader(text))
	values := map[string]any{}
	var key string
	var array []string
	inArray := false
	for {
		tok, err := d.Token()
		if err != nil {
			if err == io.EOF {
				return values, nil
			}
			return nil, err
		}
		start, ok := tok.(xml.StartElement)
		if !ok {
			if end, ok := tok.(xml.EndElement); ok && end.Name.Local == "array" {
				values[key], inArray = array, false
			}
			continue
		}
		switch start.Name.Local {
		case "key", "string":
			var s string
			if err := d.DecodeElement(&s, &start); err != nil {
				return nil, err
			}
			switch {
			case start.Name.Local == "key":
				key = s
			case inArray:
				array = append(array, s)
			default:
				values[key] = s
			}
		case "true", "false":
			values[key] = start.Name.Local == "true"
		case "array":
			array, inArray = nil, true
		}
	}
}

// runKeyCommand is what the user's Run key starts at logon. conhost
// --headless, because a console program started there otherwise opens a
// window at every login that closing would stop the server with.
func runKeyCommand(exe, config string) string {
	return fmt.Sprintf(`conhost.exe --headless "%s" serve --config="%s"`, exe, config)
}

// serverProcessScript is PowerShell printing the id of every process running
// exe with config: the server the Run key started, and only that one, so
// another copy of the server on this machine is never reported or stopped.
// Single-quoted, with a quote doubled, which is PowerShell's only escape there.
func serverProcessScript(exe, config string) string {
	q := func(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }
	return "$exe = " + q(exe) + "; $cfg = " + q("--config=\""+config+"\"") + "\n" +
		"Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -eq $exe -and " +
		"$_.CommandLine -and $_.CommandLine.Contains($cfg) } | ForEach-Object { $_.ProcessId }"
}

// splitCommandLine splits on blanks outside double quotes, which is how both
// systemd and Windows read the command lines written above. A backslash
// escapes only a quote or another backslash, so a Windows path survives.
func splitCommandLine(s string) []string {
	var words []string
	var word strings.Builder
	inWord, quoted := false, false
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == '\\' && i+1 < len(s) && (s[i+1] == '"' || s[i+1] == '\\'):
			i++
			word.WriteByte(s[i])
			inWord = true
		case c == '"':
			quoted, inWord = !quoted, true
		case (c == ' ' || c == '\t') && !quoted:
			if inWord {
				words = append(words, word.String())
				word.Reset()
				inWord = false
			}
		default:
			word.WriteByte(c)
			inWord = true
		}
	}
	if inWord {
		words = append(words, word.String())
	}
	return words
}

// serviceTarget is which server, with which config file, a service's command
// line runs: the first word that is not conhost's, and the --config= value.
func serviceTarget(words []string) (exe, config string) {
	if len(words) > 1 && strings.EqualFold(words[0], "conhost.exe") && words[1] == "--headless" {
		words = words[2:]
	}
	for i, w := range words {
		if i == 0 {
			exe = w
		} else if v, ok := strings.CutPrefix(w, "--config="); ok {
			config = v
		}
	}
	return exe, config
}
