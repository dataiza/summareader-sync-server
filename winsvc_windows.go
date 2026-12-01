//go:build windows

package main

import (
	"log"

	"github.com/pocketbase/pocketbase"
	"golang.org/x/sys/windows/svc"
)

// runningAsWindowsService is whether the service manager started this
// process, which then has to answer it or be killed as hung.
func runningAsWindowsService() bool {
	ok, err := svc.IsWindowsService()
	return err == nil && ok
}

// runWindowsService serves under the service manager until it says stop.
func runWindowsService(app *pocketbase.PocketBase) error {
	return svc.Run(serviceSCMName, serviceHandler{app})
}

type serviceHandler struct{ app *pocketbase.PocketBase }

// Execute serves in the background and answers the service manager here.
// On Stop or Shutdown the database is closed and the process ends, which
// ends the listener with it; a server that stops by itself is a failure,
// so that the recovery actions start it again.
func (h serviceHandler) Execute(_ []string, requests <-chan svc.ChangeRequest, changes chan<- svc.Status) (bool, uint32) {
	changes <- svc.Status{State: svc.StartPending}
	served := make(chan error, 1)
	go func() { served <- h.app.Start() }()
	changes <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for {
		select {
		case err := <-served:
			if err != nil {
				log.Print(err)
			}
			return false, 1
		case r := <-requests:
			switch r.Cmd {
			case svc.Interrogate:
				changes <- r.CurrentStatus
			case svc.Stop, svc.Shutdown:
				changes <- svc.Status{State: svc.StopPending}
				_ = h.app.ResetBootstrapState()
				return false, 0
			}
		}
	}
}
