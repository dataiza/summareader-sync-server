package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"
)

// The server as a service of the system it runs on: a systemd user unit on
// Linux, a launchd agent on macOS, the user's Run key on Windows. The window's
// "Start at login" is this command, and so is a NAS's one line in a shell.
//
// # Why this runs before PocketBase
//
// PocketBase opens the database for every command it knows about, and these
// run while a server — often the very service being asked about — has it
// open. main hands `service` to [runServiceCommand] before PocketBase exists;
// the copy registered on PocketBase's root is there for `--help` to list.

// The names each system knows the service by. The unit's is the one the
// window has always written, so an existing install is this command's too.
const (
	serviceUnit    = "summareader-sync.service"
	serviceLabel   = "sk.dataiza.summareader-sync"
	serviceRunName = "SummaReader Sync"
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
	var user, asJSON bool
	var http, config, exe string

	service := &cobra.Command{
		Use:   "service",
		Short: "Install, remove, start, stop or check the server as a service that starts at login",
	}
	service.PersistentFlags().BoolVar(&user, "user", false,
		"a service of the user running this, started when they log in")
	_ = service.MarkPersistentFlagRequired("user")

	install := &cobra.Command{
		Use:   "install",
		Short: "Install the service and start it; installing again updates it",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			exe, err := serviceExe(exe)
			if err != nil {
				return err
			}
			config, err := serviceConfig(config)
			if err != nil {
				return err
			}
			dataDir, err := prepareUserInstall(config, http, os.Getenv)
			if err != nil {
				return err
			}
			if err := installUserService(exe, config, dataDir); err != nil {
				return err
			}
			fmt.Fprintf(cmd.OutOrStdout(), "Installed and started: %s serve --config=%s\n", exe, config)
			return nil
		},
	}
	install.Flags().StringVar(&http, "http", "",
		"the address and port to serve, written to the config file (default: the file's, or "+defaultUserBind+")")
	install.Flags().StringVar(&config, "config", "",
		"the config file the service runs (default: the one beside the default data directory)")
	install.Flags().StringVar(&exe, "exe", "",
		"the server binary the service runs (default: this one)")

	uninstall := &cobra.Command{
		Use:   "uninstall",
		Short: "Stop and remove the service; the library and config file are kept",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if err := uninstallUserService(); err != nil {
				return err
			}
			fmt.Fprintln(cmd.OutOrStdout(), "Removed. The library and its config file are where they were.")
			return nil
		},
	}

	start := &cobra.Command{
		Use: "start", Short: "Start the installed service", Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error { return startUserService() },
	}
	stop := &cobra.Command{
		Use: "stop", Short: "Stop the installed service until it is started or the next login", Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error { return stopUserService() },
	}

	status := &cobra.Command{
		Use:   "status",
		Short: "Say whether the service is installed and running, and what it runs",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, _ []string) error {
			s, err := userServiceStatus()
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
	}
	if _, err := os.Stat(exe); err != nil {
		return "", fmt.Errorf("--exe: %w", err)
	}
	return exe, nil
}

// serviceConfig is the config file a service will run: the one given, or the
// one `serve` would find from this shell. That honours SUMMAREADER_CONFIG and
// SUMMAREADER_DIR, which the service itself will not have; prepareUserInstall
// writes down what the second one decided.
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

// prepareUserInstall gets the config file and the directories ready for a
// service, and returns the data directory the server will open.
//
// The service runs with no environment of ours, so a SUMMAREADER_DIR that
// chose the library here is written into the file as `dir`, or the service
// would open the default library instead. The address is written when given,
// or when the file has none (Ruling 9).
//
// Both directories are made now: systemd's ReadWritePaths= refuses to start a
// unit naming one that does not exist, and the failure says only NAMESPACE.
func prepareUserInstall(config, http string, getenv env) (string, error) {
	cfg, err := loadConfig(config)
	if err != nil {
		return "", err
	}
	updates := map[string]any{}
	if http == "" && cfg.HTTP == "" {
		http = defaultUserBind
	}
	if http != "" {
		if _, why := validConfigValue("http", http); why != "" {
			return "", errors.New("--http: " + why)
		}
		updates["http"] = http
	}
	if dir := getenv("SUMMAREADER_DIR"); dir != "" && cfg.Dir == "" {
		if cfg.Dir, err = filepath.Abs(dir); err != nil {
			return "", err
		}
		updates["dir"] = cfg.Dir
	}
	if len(updates) > 0 {
		if err := saveConfig(config, updates); err != nil {
			return "", err
		}
	}
	dataDir := cfg.Dir
	if dataDir == "" {
		dataDir = defaultDataDir()
	}
	for _, dir := range []string{dataDir, filepath.Dir(config)} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return "", err
		}
	}
	return dataDir, nil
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
