package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"golang.org/x/term"

	"github.com/fiberevm/studio/cloud/wire"
)

// attach connects this terminal to a sandbox's session: Claude (mode "main") or a shell. Everything typed
// goes to the sandbox; Enter ~ . detaches and leaves it running, like ssh.
func attach(ctx context.Context, c *client, s sandbox, mode string) error {
	if !term.IsTerminal(int(os.Stdin.Fd())) {
		return failf("`studio-cloud attach` needs a terminal.")
	}
	k, err := dial(ctx, c, s.ID, "cli")
	if err != nil {
		return err
	}
	defer k.close()
	// links the sandbox wants opened (signing in to Claude or GitHub) open here
	k.global = func(raw []byte) {
		if t, _, _ := wire.Header(raw); t == wire.OpenURL {
			var o struct {
				URL string `json:"url"`
			}
			if wire.JSON(raw, &o) == nil && (strings.HasPrefix(o.URL, "https://") || strings.HasPrefix(o.URL, "http://")) {
				_ = exec.Command("open", o.URL).Start()
			}
		}
	}
	fmt.Fprintf(os.Stderr, "Attaching to %s… (Enter ~ . detaches)\r\n", s.Name)
	wait, cancel := context.WithTimeout(ctx, 25*time.Minute)
	err = k.waitAgent(wait)
	cancel()
	if err != nil {
		return err
	}

	old, err := term.MakeRaw(int(os.Stdin.Fd()))
	if err != nil {
		return err
	}
	defer func() { _ = term.Restore(int(os.Stdin.Fd()), old) }()

	ended := make(chan string, 1)
	channel := k.open(func(raw []byte) {
		switch t, _, _ := wire.Header(raw); t {
		case wire.PtyData:
			_, _ = os.Stdout.Write(wire.Payload(raw))
		case wire.Error:
			var e struct {
				Message string `json:"message"`
			}
			_ = wire.JSON(raw, &e)
			select {
			case ended <- e.Message:
			default:
			}
		case wire.Close:
			select {
			case ended <- "":
			default:
			}
		}
	})
	cols, rows, _ := term.GetSize(int(os.Stdout.Fd()))
	k.send(wire.PtyOpen, channel, map[string]any{"mode": mode, "cols": cols, "rows": rows, "term": os.Getenv("TERM"), "colorterm": os.Getenv("COLORTERM")})

	resized := make(chan os.Signal, 1)
	signal.Notify(resized, syscall.SIGWINCH)
	defer signal.Stop(resized)
	go func() {
		for range resized {
			if cols, rows, err := term.GetSize(int(os.Stdout.Fd())); err == nil {
				k.send(wire.PtyResize, channel, map[string]int{"cols": cols, "rows": rows})
			}
		}
	}()

	detach := make(chan struct{})
	go func() {
		// "\r~." at the start of a line detaches, as in ssh
		buf := make([]byte, 4096)
		state := 1 // 1: just after Enter, 2: after Enter ~
		for {
			n, err := os.Stdin.Read(buf)
			if err != nil {
				return
			}
			for _, b := range buf[:n] {
				switch {
				case state == 2 && b == '.':
					close(detach)
					return
				case state == 1 && b == '~':
					state = 2
				case b == '\r' || b == '\n':
					state = 1
				default:
					state = 0
				}
			}
			k.send(wire.PtyData, channel, append([]byte(nil), buf[:n]...))
		}
	}()

	select {
	case <-detach:
		k.send(wire.Close, channel, map[string]string{})
		_ = term.Restore(int(os.Stdin.Fd()), old)
		fmt.Fprintf(os.Stderr, "\r\nDetached. %s keeps running: `studio-cloud attach %s` to come back.\n", s.Name, s.Name)
	case message := <-ended:
		_ = term.Restore(int(os.Stdin.Fd()), old)
		if message != "" {
			return failf("%s", message)
		}
		fmt.Fprintln(os.Stderr, "\r\nThe session ended.")
	case <-k.closed:
		_ = term.Restore(int(os.Stdin.Fd()), old)
		return failf("The connection to the sandbox closed.")
	}
	return nil
}
