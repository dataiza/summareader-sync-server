//go:build windows

package main

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

// A user's service is the Run key; the machine's is a Windows service, run
// as LocalSystem (Ruling 3) from its own copy of the binary (Ruling 4).

func installService(system bool, exe, config, dataDir string) error {
	if system {
		return installSystemService(exe, config, dataDir)
	}
	return installUserService(exe, config)
}

func uninstallService(system bool) error {
	if system {
		return uninstallSystemService()
	}
	return uninstallUserService()
}

func startService(system bool) error {
	if system {
		return startSystemService()
	}
	return startUserService()
}

func stopService(system bool) error {
	if system {
		return stopSystemService()
	}
	return stopUserService()
}

func serviceStatusOf(system bool) (serviceStatus, error) {
	if system {
		return systemServiceStatus()
	}
	return userServiceStatus()
}

// isAdmin is whether this process may change services: elevated, which an
// administrator's process is not until they say so.
func isAdmin() bool { return windows.GetCurrentProcessToken().IsElevated() }

func systemDataDir() string {
	dir, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, 0)
	if err != nil {
		dir = os.Getenv("ProgramData")
	}
	return filepath.Join(dir, "summareader-sync")
}

func systemBinary() string { return filepath.Join(systemDataDir(), "bin", "summareader-sync.exe") }

// installSystemService creates the service, or updates the one there is.
// Stopped first and waited for, because Windows will not replace a binary
// that is running.
func installSystemService(exe, config, _ string) error {
	m, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	s, err := m.OpenService(serviceSCMName)
	if err == nil {
		defer s.Close()
		if err := stopAndWait(s); err != nil {
			return err
		}
	}
	if err := copyBinary(exe, systemBinary()); err != nil {
		return err
	}
	args := []string{"serve", "--config=" + config}
	if s == nil {
		s, err = m.CreateService(serviceSCMName, systemBinary(), mgr.Config{
			DisplayName: serviceRunName,
			Description: "Keeps SummaReader libraries in step across devices.",
			StartType:   mgr.StartAutomatic,
		}, args...)
		if err != nil {
			return err
		}
		defer s.Close()
	} else {
		c, err := s.Config()
		if err != nil {
			return err
		}
		c.BinaryPathName = syscall.EscapeArg(systemBinary())
		for _, a := range args {
			c.BinaryPathName += " " + syscall.EscapeArg(a)
		}
		c.DisplayName, c.StartType = serviceRunName, mgr.StartAutomatic
		if err := s.UpdateConfig(c); err != nil {
			return err
		}
	}
	// Started again after a crash or after serving ends with an error (exit
	// code 1 from the handler), as the unit's Restart=on-failure and the
	// daemon's KeepAlive do; the count starts over after a day.
	if err := s.SetRecoveryActions([]mgr.RecoveryAction{
		{Type: mgr.ServiceRestart, Delay: 5 * time.Second},
	}, 24*60*60); err != nil {
		return err
	}
	if err := s.SetRecoveryActionsOnNonCrashFailures(true); err != nil {
		return err
	}
	return s.Start()
}

// The library's and the binary's directories: owned by Administrators,
// left to them and LocalSystem, and nothing inherited from ProgramData, which
// lets every user read what is in it and create things there. The config
// file holds the web page's password, and the service runs as LocalSystem
// whatever binary it finds.
const protectedSDDL = "O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"

// protectDirectory makes dir with protectedSDDL in the one call, so there is
// no moment when it carries ProgramData's permissions and somebody else can
// put a file or a directory of their own in it. One that is already there
// must pass existingDirectoryOK, read from a handle to the directory itself,
// and is then left as it is: it already has an owner and permissions only an
// administrator could have given it.
func protectDirectory(dir string) error {
	sd, err := windows.SecurityDescriptorFromString(protectedSDDL)
	if err != nil {
		return err
	}
	path, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	attrs := windows.SecurityAttributes{SecurityDescriptor: sd}
	attrs.Length = uint32(unsafe.Sizeof(attrs))
	err = windows.CreateDirectory(path, &attrs)
	if err == nil {
		return nil
	}
	if !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return err
	}
	// The handle is to whatever is at dir, not to where a junction there
	// points, so the type and the security read are of the same object.
	// What install writes afterwards goes in by name; that is safe once dir
	// is an Administrators' directory with its own permissions, since other
	// users can neither change it nor remove it from ProgramData.
	h, err := windows.CreateFile(path, windows.READ_CONTROL,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil,
		windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &info); err != nil {
		return err
	}
	return existingDirectoryOK(dir, handleMode(info.FileAttributes), func() (string, bool, bool, error) {
		return directorySecurity(h)
	})
}

// handleMode is the type existingDirectoryOK expects, from a handle's
// attributes: a reparse point of any kind is not a plain directory.
func handleMode(attrs uint32) fs.FileMode {
	switch {
	case attrs&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0:
		return fs.ModeIrregular
	case attrs&windows.FILE_ATTRIBUTE_DIRECTORY != 0:
		return fs.ModeDir
	}
	return 0
}

// directorySecurity is who owns the directory h is open on, whether that is
// LocalSystem or Administrators, and whether its permissions are its own
// rather than inherited, as they are on a directory protectDirectory made.
func directorySecurity(h windows.Handle) (string, bool, bool, error) {
	sd, err := windows.GetSecurityInfo(h, windows.SE_FILE_OBJECT,
		windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return "", false, false, err
	}
	control, _, err := sd.Control()
	if err != nil {
		return "", false, false, err
	}
	protected := control&windows.SE_DACL_PROTECTED != 0
	owner, _, err := sd.Owner()
	if err != nil {
		return "", false, false, err
	}
	for _, trusted := range []windows.WELL_KNOWN_SID_TYPE{windows.WinLocalSystemSid, windows.WinBuiltinAdministratorsSid} {
		if sid, err := windows.CreateWellKnownSid(trusted); err == nil && owner.Equals(sid) {
			return "", true, protected, nil
		}
	}
	account, domain, _, _ := owner.LookupAccount("")
	return domain + `\` + account, false, protected, nil
}

// stopAndWait asks the service to stop and waits until it has, or 30
// seconds; stopped already is done.
func stopAndWait(s *mgr.Service) error {
	status, err := s.Query()
	if err != nil {
		return err
	}
	if status.State != svc.Stopped {
		if _, err := s.Control(svc.Stop); err != nil &&
			!errors.Is(err, windows.ERROR_SERVICE_NOT_ACTIVE) {
			return err
		}
	}
	for deadline := time.Now().Add(30 * time.Second); status.State != svc.Stopped; {
		if time.Now().After(deadline) {
			return errors.New(serviceSCMName + " did not stop within 30 seconds")
		}
		time.Sleep(300 * time.Millisecond)
		if status, err = s.Query(); err != nil {
			return err
		}
	}
	return nil
}

// openSystemService is the installed service, or nil when there is none.
func openSystemService() (*mgr.Mgr, *mgr.Service, error) {
	m, err := mgr.Connect()
	if err != nil {
		return nil, nil, err
	}
	s, err := m.OpenService(serviceSCMName)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return m, nil, nil
	}
	if err != nil {
		m.Disconnect()
		return nil, nil, err
	}
	return m, s, nil
}

func uninstallSystemService() error {
	m, s, err := openSystemService()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	if s == nil {
		return nil
	}
	defer s.Close()
	if err := stopAndWait(s); err != nil {
		return err
	}
	if err := s.Delete(); err != nil {
		return err
	}
	// The binary was only ever the service's; the library around it stays.
	return os.RemoveAll(filepath.Dir(systemBinary()))
}

func startSystemService() error {
	m, s, err := openSystemService()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	if s == nil {
		return errors.New("not installed: run `service install --system` first")
	}
	defer s.Close()
	if err := s.Start(); err != nil && !errors.Is(err, windows.ERROR_SERVICE_ALREADY_RUNNING) {
		return err
	}
	return nil
}

func stopSystemService() error {
	m, s, err := openSystemService()
	if err != nil {
		return err
	}
	defer m.Disconnect()
	if s == nil {
		return nil
	}
	defer s.Close()
	return stopAndWait(s)
}

// systemServiceStatus asks for no more than reading takes, which mgr's own
// Connect and OpenService do not: the window asks without being elevated.
func systemServiceStatus() (serviceStatus, error) {
	scm, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return serviceStatus{}, err
	}
	defer windows.CloseServiceHandle(scm)
	name, err := windows.UTF16PtrFromString(serviceSCMName)
	if err != nil {
		return serviceStatus{}, err
	}
	h, err := windows.OpenService(scm, name, windows.SERVICE_QUERY_STATUS|windows.SERVICE_QUERY_CONFIG)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return serviceStatus{}, nil
	}
	if err != nil {
		return serviceStatus{}, err
	}
	s := &mgr.Service{Name: serviceSCMName, Handle: h}
	defer s.Close()
	c, err := s.Config()
	if err != nil {
		return serviceStatus{}, err
	}
	status, err := s.Query()
	if err != nil {
		return serviceStatus{}, err
	}
	exe, config := serviceTarget(splitCommandLine(c.BinaryPathName))
	return serviceStatus{Installed: true, Running: status.State == svc.Running, Config: config, Exe: exe}, nil
}

// The user's Run key rather than a logon task: making a task that starts at
// logon wants administrator rights, and a service of one user must not.
const runKeyPath = `Software\Microsoft\Windows\CurrentVersion\Run`

// installedRunCommand is the Run key's value, and whether there is one.
func installedRunCommand() (string, bool) {
	key, err := registry.OpenKey(registry.CURRENT_USER, runKeyPath, registry.QUERY_VALUE)
	if err != nil {
		return "", false
	}
	defer key.Close()
	command, _, err := key.GetStringValue(serviceRunName)
	return command, err == nil
}

// Stopped and started again, so that installing again is an update. Stopped
// first, while the Run key still names the server that is running.
func installUserService(exe, config string) error {
	if err := stopUserService(); err != nil {
		return err
	}
	key, _, err := registry.CreateKey(registry.CURRENT_USER, runKeyPath, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	if err := key.SetStringValue(serviceRunName, runKeyCommand(exe, config)); err != nil {
		return err
	}
	return startUserService()
}

func uninstallUserService() error {
	if _, ok := installedRunCommand(); !ok {
		return nil
	}
	if err := stopUserService(); err != nil {
		return err
	}
	key, err := registry.OpenKey(registry.CURRENT_USER, runKeyPath, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	return key.DeleteValue(serviceRunName)
}

// startUserService runs the Run key's own command line, detached, as a logon
// would. Already running is done.
func startUserService() error {
	command, ok := installedRunCommand()
	if !ok {
		return errors.New("not installed: run `service install --user` first")
	}
	pids, err := serverPIDs()
	if err != nil || len(pids) > 0 {
		return err
	}
	cmd := exec.Command("conhost.exe")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CmdLine:       command,
		CreationFlags: windows.DETACHED_PROCESS | windows.CREATE_NEW_PROCESS_GROUP,
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}

// stopUserService ends the server the Run key started and no other. conhost
// goes with it, having nothing left to host.
func stopUserService() error {
	pids, err := serverPIDs()
	if err != nil {
		return err
	}
	for _, pid := range pids {
		p, err := windows.OpenProcess(windows.PROCESS_TERMINATE|windows.SYNCHRONIZE, false, pid)
		if err != nil {
			return err
		}
		err = windows.TerminateProcess(p, 0)
		if err == nil {
			// TerminateProcess only asks. A reinstall starts the server
			// straight after, and a dying one still holding the port, or
			// still listed, makes that start fail or look done.
			_, err = windows.WaitForSingleObject(p, 5000)
		}
		windows.CloseHandle(p)
		if err != nil {
			return err
		}
	}
	return nil
}

// serverPIDs is every process running the installed exe with its config.
// Asked of PowerShell, the one thing on every Windows that reads another
// process's command line; encoded, so no path is ever re-quoted on the way.
func serverPIDs() ([]uint32, error) {
	command, ok := installedRunCommand()
	if !ok {
		return nil, nil
	}
	exe, config := serviceTarget(splitCommandLine(command))
	script := utf16.Encode([]rune(serverProcessScript(exe, config)))
	raw := make([]byte, 2*len(script))
	for i, u := range script {
		binary.LittleEndian.PutUint16(raw[2*i:], u)
	}
	out, err := runTool("powershell.exe", "-NoProfile", "-NonInteractive",
		"-EncodedCommand", base64.StdEncoding.EncodeToString(raw))
	if err != nil {
		return nil, err
	}
	var pids []uint32
	for _, field := range strings.Fields(out) {
		if n, err := strconv.ParseUint(field, 10, 32); err == nil {
			pids = append(pids, uint32(n))
		}
	}
	return pids, nil
}

func userServiceStatus() (serviceStatus, error) {
	command, ok := installedRunCommand()
	if !ok {
		return serviceStatus{}, nil
	}
	exe, config := serviceTarget(splitCommandLine(command))
	pids, err := serverPIDs()
	if err != nil {
		return serviceStatus{}, err
	}
	return serviceStatus{Installed: true, Running: len(pids) > 0, Config: config, Exe: exe}, nil
}
