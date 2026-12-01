package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/spf13/cobra"
)

// The server as a service of the system it runs on. For one user (--user): a
// systemd user unit on Linux, a launchd agent on macOS, the user's Run key on
// Windows. For the machine (--system), started at boot whoever logs in: a
// systemd system unit run by its own account, a launchd daemon, a Windows
// service. The window's "Start at login" is this command, and so is a NAS's
// one line in a shell.
//
// # Why this runs before PocketBase
//
// PocketBase opens the database for every command it knows about, and these
// run while a server — often the very service being asked about — has it
// open. main hands `service` to [runServiceCommand] before PocketBase exists;
// the copy registered on PocketBase's root is there for `--help` to list.

// The names each system knows the service by. The unit's is the one the
// window has always written, so an existing install is this command's too.
// The Windows service's name has no space in it, so `sc` and `net start` take
// it unquoted; its display name is the Run key's.
const (
	serviceUnit    = "summareader-sync.service"
	serviceLabel   = "sk.dataiza.summareader-sync"
	serviceRunName = "SummaReader Sync"
	serviceSCMName = "SummaReaderSync"
)

// serviceStatus is `service status --json`. Exe and config are what the
// installed service runs, read back from it, and empty when none is installed.
type serviceStatus struct {
	Installed bool   `json:"installed"`
	Running   bool   `json:"running"`
	Config    string `json:"config"`
	Exe       string `json:"exe"`
}

// The bind a user service gets when neither --http nor the file names one:
// the window's address, rather than PocketBase's 8090.
const defaultUserBind = "127.0.0.1:8099"

// A system service exists for a NAS, which is reached from other machines
// (Ruling 9).
const defaultSystemBind = "0.0.0.0:8099"

// What every --system command but status says to somebody who is not an
// administrator, before the service manager says something less helpful.
const adminMessage = "Run it as an administrator (sudo on Linux and macOS)."

var errServiceUnsupported = errors.New("services are not supported on this system; run `serve` from its own service manager")

func runServiceCommand(args []string) int {
	root := serviceRoot()
	root.SetArgs(args)
	if root.Execute() != nil {
		return 1
	}
	return 0
}

// serviceRoot is a root of its own, so usage reads `summareader-sync service …`
// without PocketBase's.
func serviceRoot() *cobra.Command {
	root := &cobra.Command{Use: "summareader-sync", SilenceUsage: true}
	root.AddCommand(serviceCommand())
	return root
}

func serviceCommand() *cobra.Command {
	var user, system, asJSON bool
	var http, config, exe, copyFrom, passwordOut string

	service := &cobra.Command{
		Use:   "service",
		Short: "Install, remove, start, stop or check the server as a service that starts at login or at boot",
	}
	service.PersistentFlags().BoolVar(&user, "user", false,
		"a service of the user running this, started when they log in")
	service.PersistentFlags().BoolVar(&system, "system", false,
		"a service of the machine, started at boot (needs an administrator)")
	service.MarkFlagsOneRequired("user", "system")
	service.MarkFlagsMutuallyExclusive("user", "system")

	// Every --system command but status changes the machine.
	admin := func() error {
		if system && !isAdmin() {
			return errors.New(adminMessage)
		}
		return nil
	}

	install := &cobra.Command{
		Use:   "install",
		Short: "Install the service and start it; installing again updates it",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) (err error) {
			if err := admin(); err != nil {
				return err
			}
			// Said after an install that worked, on stderr: both kinds of
			// service start on their own and contend for the port. Asked of
			// the user running this, so under sudo on Linux it is root's user
			// services and not the invoking user's; ponytail: good enough
			// for a warning, SUDO_USER's home if that is ever missed.
			defer func() {
				if err != nil {
					return
				}
				if other, err := serviceStatusOf(!system); err == nil {
					if warning := otherServiceWarning(system, other); warning != "" {
						fmt.Fprintln(cmd.ErrOrStderr(), warning)
					}
				}
			}()
			if system {
				return installSystem(cmd, http, exe, copyFrom, passwordOut, config)
			}
			if copyFrom != "" || passwordOut != "" {
				return errors.New("--copy-from and --password-out are for --system")
			}
			exe, err := serviceExe(exe)
			if err != nil {
				return err
			}
			config, err := serviceConfig(config)
			if err != nil {
				return err
			}
			// The service runs with no environment of ours, so a
			// SUMMAREADER_DIR that chose the library here is written down.
			cfg, err := prepareInstall(config, http, defaultUserBind, os.Getenv("SUMMAREADER_DIR"))
			if err != nil {
				return err
			}
			if err := installService(false, exe, config, cfg.Dir); err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			fmt.Fprintf(out, "Installed and started: %s serve --config=%s\n", exe, config)
			printPassword(out, serviceAddress(cfg.HTTP), cfg.OperatorToken, "")
			return nil
		},
	}
	install.Flags().StringVar(&http, "http", "",
		"the address and port to serve, written to the config file (default: the file's, or "+
			defaultUserBind+"; "+defaultSystemBind+" for --system)")
	install.Flags().StringVar(&config, "config", "",
		"the config file the service runs (default: the one beside the default data directory; fixed for --system)")
	install.Flags().StringVar(&exe, "exe", "",
		"the server binary the service runs, or for --system copies to its own place (default: this one)")
	install.Flags().StringVar(&copyFrom, "copy-from", "",
		"--system: copy the library in this directory to the service's, which must not have one yet")
	install.Flags().StringVar(&passwordOut, "password-out", "",
		`--system: write {"address","password","fingerprint"} to this file instead of printing them`)

	uninstall := &cobra.Command{
		Use:   "uninstall",
		Short: "Stop and remove the service; the library and config file are kept",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if err := admin(); err != nil {
				return err
			}
			if err := uninstallService(system); err != nil {
				return err
			}
			if system {
				fmt.Fprintf(cmd.OutOrStdout(), "Removed. The library and its config file are kept in %s.\n", systemDataDir())
			} else {
				fmt.Fprintln(cmd.OutOrStdout(), "Removed. The library and its config file are where they were.")
			}
			return nil
		},
	}

	start := &cobra.Command{
		Use: "start", Short: "Start the installed service", Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			if err := admin(); err != nil {
				return err
			}
			return startService(system)
		},
	}
	stop := &cobra.Command{
		Use: "stop", Short: "Stop the installed service until it is started, the next login or the next boot", Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			if err := admin(); err != nil {
				return err
			}
			return stopService(system)
		},
	}

	status := &cobra.Command{
		Use:   "status",
		Short: "Say whether the service is installed and running, and what it runs",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			s, err := serviceStatusOf(system)
			if err != nil {
				return err
			}
			out := cmd.OutOrStdout()
			if asJSON {
				return json.NewEncoder(out).Encode(s)
			}
			switch {
			case !s.Installed:
				fmt.Fprintln(out, "Not installed.")
			case s.Running:
				fmt.Fprintf(out, "Installed and running: %s serve --config=%s\n", s.Exe, s.Config)
			default:
				fmt.Fprintf(out, "Installed, not running: %s serve --config=%s\n", s.Exe, s.Config)
			}
			return nil
		},
	}
	status.Flags().BoolVar(&asJSON, "json", false,
		`print {"installed","running","config","exe"} as JSON`)

	service.AddCommand(install, uninstall, start, stop, status)
	return service
}

// otherServiceWarning is what to say when the other kind of service than the
// one just installed is installed too, or nothing.
func otherServiceWarning(system bool, other serviceStatus) string {
	if !other.Installed {
		return ""
	}
	if system {
		return "Warning: a user service is installed too, and starts at login on the same port. " +
			"Remove it with `summareader-sync service uninstall --user`."
	}
	return "Warning: a system service is installed too, and starts at boot on the same port. " +
		"Remove one of them; the system one with `sudo summareader-sync service uninstall --system`."
}

// installSystem is `install --system`: the library at the machine's place,
// the binary copied beside it (Ruling 4), the service started, and then what
// the web page needs to be reached and trusted.
func installSystem(cmd *cobra.Command, http, exe, copyFrom, passwordOut, config string) error {
	dataDir := systemDataDir()
	if dataDir == "" {
		return errServiceUnsupported
	}
	if want := filepath.Join(dataDir, configName); config != "" && config != want {
		return fmt.Errorf("a system service's config file is %s; --config cannot move it", want)
	}
	config = filepath.Join(dataDir, configName)
	exe, err := serviceExe(exe)
	if err != nil {
		return err
	}
	// Made and closed to other users before the password is written in it,
	// and the binary's directory too, which the service runs from. Chmod as
	// well, for a directory that was already there with wider permissions.
	for _, dir := range []string{dataDir, filepath.Dir(systemBinary())} {
		if err := protectDirectory(dir); err != nil {
			return err
		}
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(dataDir, 0o700); err != nil {
		return err
	}
	if copyFrom != "" {
		if err := copyLibrary(copyFrom, dataDir); err != nil {
			return err
		}
	}
	cfg, err := prepareInstall(config, http, defaultSystemBind, dataDir)
	if err != nil {
		return err
	}
	if err := installService(true, exe, config, cfg.Dir); err != nil {
		return err
	}
	certPath := filepath.Join(cfg.Dir, certFile)
	if cfg.TLSCert != "" {
		certPath = cfg.TLSCert
	}
	fp, err := waitForCertificate(certPath, 30*time.Second)
	if err != nil {
		return err
	}
	// The certificate may be from before, copied or installed earlier, so it
	// says nothing about this start. Success has to mean running: the window
	// takes it to.
	if err := waitForRunning(10 * time.Second); err != nil {
		return err
	}
	address := serviceAddress(cfg.HTTP)
	if passwordOut != "" {
		return writePasswordFile(passwordOut, address, cfg.OperatorToken, fp)
	}
	out := cmd.OutOrStdout()
	fmt.Fprintf(out, "Installed and started: %s serve --config=%s\n", systemBinary(), config)
	printPassword(out, address, cfg.OperatorToken, fp)
	if runtime.GOOS == "windows" {
		fmt.Fprintf(out, "To read the password again, as administrator: type \"%s\"\n", config)
	} else {
		fmt.Fprintf(out, "To read the password again: sudo cat '%s'\n", config)
	}
	return nil
}

// existingDirectoryOK decides whether a system service may take over a
// directory that was already there before install made it. Only a plain
// directory: what install writes there goes through a junction or a link to
// wherever it points, and whoever made it could point it at a directory of
// their own. Only one LocalSystem or Administrators own: any other owner could
// change its permissions back. And only one whose permissions are its own,
// as on one an earlier install made: one that inherited them could have had
// anything put in it by anybody. security is asked only of a plain
// directory, so that nothing behind a junction is read.
func existingDirectoryOK(dir string, mode fs.FileMode, security func() (owner string, trusted, protected bool, err error)) error {
	if mode.Type() != fs.ModeDir {
		return fmt.Errorf("%s is already there and is not a plain directory; remove it and install again", dir)
	}
	owner, trusted, protected, err := security()
	if err != nil {
		return err
	}
	if !trusted {
		return fmt.Errorf("%s belongs to %s, not to Administrators; remove it, "+
			"or make Administrators its owner, and install again", dir, owner)
	}
	if !protected {
		return fmt.Errorf("%s is already there and was not made by this install, so others "+
			"may have put things in it; remove or move it, and install again", dir)
	}
	return nil
}

// waitForRunning is whether the system service runs, asked until it does or
// the limit passes: a service manager says started before the server is.
func waitForRunning(limit time.Duration) error {
	deadline := time.Now().Add(limit)
	for {
		s, err := serviceStatusOf(true)
		if err == nil && s.Running {
			return nil
		}
		if time.Now().After(deadline) {
			if err != nil {
				return err
			}
			return fmt.Errorf("the service was installed, but is not running after %s; "+
				"see `summareader-sync service status --system` and its log", limit)
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// printPassword says how to reach the web page. The password is printed on
// the terminal of whoever just installed the server, which is theirs.
func printPassword(out io.Writer, address, password, fingerprint string) {
	fmt.Fprintf(out, "Address: %s\n", address)
	fmt.Fprintf(out, "Web page password: %s\n", password)
	if fingerprint != "" {
		fmt.Fprintf(out, "Certificate fingerprint (SHA-256): %s\n", displayFingerprint(fingerprint))
	}
}

// writePasswordFile is --password-out: for the window, which ran the install
// elevated and cannot read the config file it wrote. Removed first and then
// made exclusively, so that a link planted at the path is never written
// through; handed to whoever asked sudo or pkexec, so that they can read it.
//
// The fingerprint is the lowercase hex /operator/pairing reports and the
// window pins, not the pairs printed for a person.
func writePasswordFile(path, address, password, fingerprint string) error {
	encoded, err := json.Marshal(struct {
		Address     string `json:"address"`
		Password    string `json:"password"`
		Fingerprint string `json:"fingerprint"`
	}{address, password, fingerprint})
	if err != nil {
		return err
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(append(encoded, '\n'))
	// On the open file, not the path: by name, root would follow whatever
	// link had been put in its place since.
	for _, name := range []string{"SUDO_UID", "PKEXEC_UID"} {
		if uid, cerr := strconv.Atoi(os.Getenv(name)); err == nil && cerr == nil {
			err = f.Chown(uid, -1)
			break
		}
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// serviceAddress is where the web page is, from the address the server binds:
// this machine, when it binds every address.
func serviceAddress(bind string) string {
	host, port, err := net.SplitHostPort(bind)
	if err != nil {
		return "https://" + bind
	}
	if ip := net.ParseIP(host); host == "" || (ip != nil && ip.IsUnspecified()) {
		host = "127.0.0.1"
	}
	return "https://" + net.JoinHostPort(host, port)
}

// waitForCertificate is the fingerprint of the certificate the service
// serves, once the service has made it: at its first start, a moment after
// the service manager says it started.
func waitForCertificate(path string, limit time.Duration) (string, error) {
	deadline := time.Now().Add(limit)
	for {
		fp, err := fingerprintOfFile(path)
		if err == nil {
			return fp, nil
		}
		if time.Now().After(deadline) {
			return "", fmt.Errorf("the service started, but %s did not appear in %s; "+
				"see whether it is running with `summareader-sync service status --system`", path, limit)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// copyLibrary is --copy-from (Ruling 5): the whole directory, except its
// config file, because the service has its own. A copy, so the original is
// still there if anything goes wrong, and never over a library that already
// exists, so nothing anybody has is replaced.
func copyLibrary(from, to string) error {
	if _, err := os.Stat(filepath.Join(to, "data.db")); err == nil {
		return fmt.Errorf("%s already has a library (data.db); nothing was copied", to)
	}
	if info, err := os.Stat(from); err != nil || !info.IsDir() {
		return fmt.Errorf("--copy-from %s: not a directory", from)
	}
	return filepath.WalkDir(from, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(from, path)
		if err != nil {
			return err
		}
		target := filepath.Join(to, rel)
		switch {
		case d.IsDir():
			return os.MkdirAll(target, 0o700)
		case rel == configName || !d.Type().IsRegular():
			return nil
		}
		return copyFile(path, target, 0o600)
	})
}

// copyBinary puts the server where a system service runs it from (Ruling 4).
// Beside the target and renamed over it, so a running copy keeps its file
// and the next start gets the new one.
func copyBinary(from, to string) error {
	if a, err := os.Stat(from); err == nil {
		if b, err := os.Stat(to); err == nil && os.SameFile(a, b) {
			return nil
		}
	}
	if err := os.MkdirAll(filepath.Dir(to), 0o755); err != nil {
		return err
	}
	// Removed first, so a file somebody else put there is not the one
	// written into and run.
	tmp := to + ".new"
	if err := os.Remove(tmp); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if err := copyFile(from, tmp, 0o755); err != nil {
		return err
	}
	return os.Rename(tmp, to)
}

func copyFile(from, to string, mode os.FileMode) error {
	src, err := os.Open(from)
	if err != nil {
		return err
	}
	defer src.Close()
	dst, err := os.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(dst, src); err != nil {
		dst.Close()
		return err
	}
	if err := dst.Close(); err != nil {
		return err
	}
	return os.Chmod(to, mode)
}

// serviceExe is the binary a service will run: the one given, or this one
// with its symlinks resolved.
//
// Never one inside an AppImage. Its mount is under /tmp/.mount_* and gone
// when the AppImage closes, and a service pointing there fails at every login
// from then on, quietly. The window passes the copy it keeps outside.
func serviceExe(given string) (string, error) {
	exe := given
	if exe == "" {
		self, err := os.Executable()
		if err != nil {
			return "", err
		}
		if exe, err = filepath.EvalSymlinks(self); err != nil {
			return "", err
		}
	}
	exe, err := filepath.Abs(exe)
	if err != nil {
		return "", err
	}
	resolved, _ := filepath.EvalSymlinks(exe)
	for _, p := range []string{exe, resolved} {
		if strings.Contains(filepath.ToSlash(p), "/.mount_") {
			return "", fmt.Errorf("%s is inside an AppImage, which is gone when it closes; "+
				"pass --exe with a copy of the server outside it", p)
		}
		// macOS runs an app opened where it was downloaded from a read-only
		// copy at a random path, gone after a reboot.
		if strings.Contains(filepath.ToSlash(p), "/AppTranslocation/") {
			return "", fmt.Errorf("%s is a temporary copy macOS runs the app from; "+
				"move the app to Applications first, then open it from there", p)
		}
	}
	if _, err := os.Stat(exe); err != nil {
		return "", fmt.Errorf("--exe: %w", err)
	}
	return exe, nil
}

// serviceConfig is the config file a user service will run: the one given,
// or the one `serve` would find from this shell. That honours
// SUMMAREADER_CONFIG and SUMMAREADER_DIR, which the service itself will not
// have; prepareInstall writes down what the second one decided.
func serviceConfig(given string) (string, error) {
	config := given
	if config == "" {
		config = configPath(nil, os.Getenv)
	}
	if config == "" {
		return "", errors.New("there is no home directory to keep the config file in; pass --config")
	}
	return filepath.Abs(config)
}

// prepareInstall gets the config file and the directories ready for a
// service, and returns the file as the service will read it, with Dir the
// data directory the server will open.
//
// dir is written as the file's `dir` when the file has none: a user's
// SUMMAREADER_DIR, or a system service's place, which is no user's default.
// The address is written when given, or bind when the file has none (Ruling
// 9). The two passwords are made where the file has none: installed from a
// shell, nobody else will set the web page's, and the page is off without it.
//
// Both directories are made now: systemd's ReadWritePaths= refuses to start a
// unit naming one that does not exist, and the failure says only NAMESPACE.
func prepareInstall(config, http, bind, dir string) (Config, error) {
	cfg, err := loadConfig(config)
	if err != nil {
		return cfg, err
	}
	updates := map[string]any{}
	if http == "" && cfg.HTTP == "" {
		http = bind
	}
	if http != "" {
		if _, why := validConfigValue("http", http); why != "" {
			return cfg, errors.New("--http: " + why)
		}
		cfg.HTTP, updates["http"] = http, http
	}
	if dir != "" && cfg.Dir == "" {
		if cfg.Dir, err = filepath.Abs(dir); err != nil {
			return cfg, err
		}
		updates["dir"] = cfg.Dir
	}
	for key, token := range map[string]*string{
		"operator_token": &cfg.OperatorToken,
		"metrics_token":  &cfg.MetricsToken,
	} {
		if *token == "" {
			if *token, err = newToken(); err != nil {
				return cfg, err
			}
			updates[key] = *token
		}
	}
	if err := saveConfig(config, updates); err != nil {
		return cfg, err
	}
	if cfg.Dir == "" {
		cfg.Dir = defaultDataDir()
	}
	for _, d := range []string{cfg.Dir, filepath.Dir(config)} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return cfg, err
		}
	}
	return cfg, nil
}

// runTool runs a service manager's command and, when it fails, says what the
// tool said: "exit status 1" tells nobody anything.
func runTool(name string, args ...string) (string, error) {
	out, err := exec.Command(name, args...).CombinedOutput()
	if err != nil {
		said := strings.TrimSpace(string(out))
		if said == "" {
			said = err.Error()
		}
		return string(out), fmt.Errorf("%s %s: %s", name, strings.Join(args, " "), said)
	}
	return string(out), nil
}
