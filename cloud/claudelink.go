package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"regexp"
	"sort"
	"syscall"

	"github.com/creack/pty"
	"golang.org/x/term"
)

// Linking a Claude account: run `claude setup-token` here (in a
// pty, so its browser sign-in and prompts work as usual), catch the long-lived token it prints, and store
// it with Studio's server so every sandbox starts with Claude signed in as you.

var (
	claudeToken  = regexp.MustCompile(`sk-ant-oat\d+-[A-Za-z0-9_-]{20,}`)
	escapeCodes  = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*(\x07|\x1b\\)`)
	captureWidth = uint16(400) // wide enough that the token is printed on one unbroken line
)

type claudeLink struct {
	Linked bool   `json:"linked"`
	Hint   string `json:"hint"`
}

func claudeLinked(ctx context.Context, c *client) bool {
	var l claudeLink
	return c.call(ctx, "GET", "/v1/claude", nil, &l) == nil && l.Linked
}

func linkClaude(ctx context.Context, c *client, token string) error {
	if token == "" {
		path, err := exec.LookPath("claude")
		if err != nil {
			return failf("Claude Code isn't installed on this machine. Install it, or pass the token: `studio-cloud claude-link --token sk-ant-oat…` (from `claude setup-token`).")
		}
		if !term.IsTerminal(int(os.Stdin.Fd())) {
			return failf("Run `studio-cloud claude-link` in a terminal (it opens Claude's sign-in), or pass --token.")
		}
		fmt.Fprint(os.Stderr, "Running `claude setup-token`: approve in your browser. The token is sent to your Studio account only.\n\n")
		rows := uint16(30)
		if _, h, err := term.GetSize(int(os.Stdout.Fd())); err == nil {
			rows = uint16(h)
		}
		cmd := exec.Command(path, "setup-token")
		tty, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: captureWidth, Rows: rows})
		if err != nil {
			return err
		}
		old, err := term.MakeRaw(int(os.Stdin.Fd()))
		if err == nil {
			defer func() { _ = term.Restore(int(os.Stdin.Fd()), old) }()
		}
		interrupted := make(chan os.Signal, 1)
		signal.Notify(interrupted, syscall.SIGTERM)
		go func() { <-interrupted; _ = cmd.Process.Kill() }()
		go func() { _, _ = io.Copy(tty, os.Stdin) }()
		var out bytes.Buffer
		_, _ = io.Copy(io.MultiWriter(os.Stdout, &out), tty)
		_ = cmd.Wait()
		_ = tty.Close()
		if old != nil {
			_ = term.Restore(int(os.Stdin.Fd()), old)
		}
		// Escape sequences become spaces, so text printed after the token can't be glued onto it; a redraw
		// can print it more than once, and the longest match is the whole of it.
		found := claudeToken.FindAllString(escapeCodes.ReplaceAllString(out.String(), " "), -1)
		sort.Slice(found, func(i, j int) bool { return len(found[i]) > len(found[j]) })
		if len(found) == 0 {
			return failf("\nDidn't find a token in what `claude setup-token` printed. You can paste it instead: `studio-cloud claude-link --token sk-ant-oat…`")
		}
		token = found[0]
	}
	if !claudeToken.MatchString(token) {
		return failf("That doesn't look like a token from `claude setup-token` (it starts with sk-ant-oat).")
	}
	var l claudeLink
	if err := c.call(ctx, "PUT", "/v1/claude", map[string]string{"token": token}, &l); err != nil {
		return err
	}
	fmt.Fprintln(os.Stderr, "\nClaude account linked. New sandboxes start signed in as you (in a running one, restart Claude).")
	return nil
}
