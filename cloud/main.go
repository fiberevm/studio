// studio-cloud is the working half of Studio Cloud. It sends a Claude Code session (and the repository it is
// working in) to a sandbox, and attaches a terminal to one. Studio runs it for ⌘I (Sources/Studio/
// CloudHandoff.swift) and bundles it next to its own binary; it also works by itself in a terminal. It
// talks to Studio's server as the signed-in user.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"text/tabwriter"
)

const usage = `studio-cloud: Studio's cloud sandboxes from the command line

  studio-cloud login                       sign in (opens your browser)
  studio-cloud handoff [--session ID] [--sandbox NAME] [--provider NAME] [--mcp a,b]
                                           move a Claude Code session into a sandbox: syncs the repository
                                           (uncommitted work included) and resumes the conversation there
  studio-cloud attach NAME [--shell]       this terminal, on the sandbox's Claude (or a shell). Enter ~ . detaches
  studio-cloud exec NAME -- COMMAND…       run a command in a sandbox
  studio-cloud ls                          your sandboxes
  studio-cloud new [--name N] [--provider P] [--size S]
  studio-cloud start | stop | rm NAME
  studio-cloud mcp                         the MCP servers that can go to a sandbox (yours here, and your account's)
  studio-cloud claude-link [--token T]     sign your sandboxes in to Claude as you (runs claude setup-token once)
  studio-cloud install-command             add /cloud to Claude Code (~/.claude/commands/cloud.md)
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := run_(ctx, os.Args[1:]); err != nil {
		var u userError
		if errors.As(err, &u) {
			fmt.Fprintln(os.Stderr, u.message)
		} else if !errors.Is(err, context.Canceled) {
			fmt.Fprintln(os.Stderr, "studio-cloud:", err)
		}
		os.Exit(1)
	}
}

func run_(ctx context.Context, args []string) error {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Print(usage)
		return nil
	}
	command, args := args[0], args[1:]
	if command == "login" {
		return login(ctx)
	}
	if command == "install-command" {
		return installCommand()
	}
	c, err := newClient(ctx)
	if err != nil {
		return err
	}
	named := func(args []string) (sandbox, error) {
		if len(args) == 0 {
			return sandbox{}, failf("Which sandbox? `studio-cloud ls` lists yours.")
		}
		return c.find(ctx, args[0])
	}

	switch command {
	case "ls":
		all, err := c.sandboxes(ctx)
		if err != nil {
			return err
		}
		w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
		fmt.Fprintln(w, "NAME\tSTATE\tPROVIDER\tSIZE\tID")
		for _, s := range all {
			state := s.State
			if s.StateReason != "" {
				state += " (" + s.StateReason + ")"
			}
			fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", s.Name, state, s.Provider, s.Size, s.ID)
		}
		return w.Flush()

	case "new":
		f := flag.NewFlagSet("new", flag.ContinueOnError)
		name, provider, size := f.String("name", "", ""), f.String("provider", "", ""), f.String("size", "", "")
		if err := f.Parse(args); err != nil {
			return failf("%v", err)
		}
		var s sandbox
		if err := c.call(ctx, "POST", "/v1/boxes", map[string]string{"name": *name, "provider": *provider, "size": *size}, &s); err != nil {
			return err
		}
		p := newProgress()
		if s, err = c.waitRunning(ctx, s, p.set); err != nil {
			return err
		}
		p.done(fmt.Sprintf("%s is running on %s (%s).", s.Name, s.Provider, p.elapsed()))
		return nil

	case "start":
		s, err := named(args)
		if err != nil {
			return err
		}
		p := newProgress()
		if s, err = c.waitRunning(ctx, s, p.set); err != nil {
			return err
		}
		p.done(s.Name + " is running.")
		return nil

	case "stop":
		s, err := named(args)
		if err != nil {
			return err
		}
		return c.call(ctx, "POST", "/v1/boxes/"+s.ID+"/stop", nil, nil)

	case "rm":
		s, err := named(args)
		if err != nil {
			return err
		}
		return c.call(ctx, "DELETE", "/v1/boxes/"+s.ID, nil, nil)

	case "exec":
		s, err := named(args)
		if err != nil {
			return err
		}
		argv := args[1:]
		if len(argv) > 0 && argv[0] == "--" {
			argv = argv[1:]
		}
		if len(argv) == 0 {
			return failf("Run what? `studio-cloud exec %s -- ls -la`", s.Name)
		}
		if s, err = c.waitRunning(ctx, s, func(string) {}); err != nil {
			return err
		}
		k, err := dial(ctx, c, s.ID, "cli")
		if err != nil {
			return err
		}
		defer k.close()
		if err := k.waitAgent(ctx); err != nil {
			return err
		}
		res, err := k.exec(ctx, argv, nil, nil, func(stderr bool, b []byte) {
			if stderr {
				_, _ = os.Stderr.Write(b)
			} else {
				_, _ = os.Stdout.Write(b)
			}
		})
		if err != nil {
			return err
		}
		if res.code != 0 {
			os.Exit(res.code)
		}
		return nil

	case "attach":
		f := flag.NewFlagSet("attach", flag.ContinueOnError)
		shell := f.Bool("shell", false, "")
		rest := []string{}
		for _, a := range args { // flags may come after the name
			if strings.HasPrefix(a, "-") {
				_ = f.Parse([]string{a})
			} else {
				rest = append(rest, a)
			}
		}
		s, err := named(rest)
		if err != nil {
			return err
		}
		mode := "main"
		if *shell {
			mode = "shell"
		}
		return attach(ctx, c, s, mode)

	case "mcp":
		// what could go with a session from this folder: for Studio's ⌘I panel (--json) and for people
		cwd, _ := os.Getwd()
		choices, err := mcpChoices(ctx, c, cwd)
		if err != nil {
			return err
		}
		if len(args) > 0 && args[0] == "--json" {
			if choices == nil {
				choices = []mcpChoice{}
			}
			line, _ := json.Marshal(map[string]any{"servers": choices})
			fmt.Println(string(line))
			return nil
		}
		w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
		fmt.Fprintln(w, "NAME\tKIND\tWHERE\tGOES TO SANDBOXES\t")
		for _, ch := range choices {
			goes := "yes"
			if !ch.Pushable {
				goes = "no: " + ch.Reason
			} else if !ch.Default {
				goes = "when chosen"
			}
			fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", ch.Name, ch.Transport, ch.Where, goes, ch.Summary)
		}
		return w.Flush()

	case "claude-link":
		f := flag.NewFlagSet("claude-link", flag.ContinueOnError)
		token := f.String("token", "", "")
		if err := f.Parse(args); err != nil {
			return failf("%v", err)
		}
		return linkClaude(ctx, c, *token)

	case "handoff":
		f := flag.NewFlagSet("handoff", flag.ContinueOnError)
		var o handoffOptions
		f.StringVar(&o.session, "session", "", "")
		f.StringVar(&o.sandbox, "sandbox", "", "")
		f.StringVar(&o.provider, "provider", "", "")
		format := f.String("progress", "", "")
		mcp := f.String("mcp", "\x00", "")
		if err := f.Parse(args); err != nil {
			return failf("%v", err)
		}
		if *mcp != "\x00" { // given, even if empty: exactly these
			names := []string{}
			for _, n := range strings.Split(*mcp, ",") {
				if n = strings.TrimSpace(n); n != "" {
					names = append(names, n)
				}
			}
			o.mcp = &names
		}
		if o.sandbox == "" && f.NArg() > 0 {
			o.sandbox = f.Arg(0)
		}
		o.json = *format == "json"
		s, err := handoff(ctx, c, o)
		if o.json {
			// Studio reads these: the last line is the result, or what went wrong
			out := map[string]any{"done": err == nil, "claude_linked": err != nil || claudeLinked(ctx, c)}
			if err != nil {
				out["error"] = err.Error()
			} else {
				out["sandbox"] = map[string]string{"id": s.ID, "name": s.Name}
			}
			line, _ := json.Marshal(out)
			fmt.Println(string(line))
			if err != nil {
				os.Exit(1)
			}
			return nil
		}
		if err != nil {
			return err
		}
		fmt.Printf("Continue in a terminal: studio-cloud attach %s\n", s.Name)
		fmt.Printf("Continue in the browser: https://app.getstudio.dev/#sandboxes/%s\n", s.ID)
		if !claudeLinked(ctx, c) {
			fmt.Println("Claude in the sandbox isn't signed in yet: run `studio-cloud claude-link` once in a terminal, and every sandbox starts signed in as you. (Or sign in there with /login.)")
		}
		return nil
	}
	return failf("Unknown command %q.\n\n%s", command, usage)
}

// The /cloud command for Claude Code: it runs the handoff with the session's own id and has Claude report
// the result. In Studio, Claude also opens the sandbox in a tab.
const cloudCommand = `---
description: Send this conversation to a cloud sandbox (syncs the repo and resumes this session there)
argument-hint: "[sandbox name]"
allowed-tools: Bash(studio-cloud handoff:*)
---
!` + "`studio-cloud handoff --session ${CLAUDE_SESSION_ID} $ARGUMENTS 2>&1`" + `

The output above comes from moving this Claude Code session into a cloud sandbox. In one or two short lines, tell the user whether it worked and how to continue (the ` + "`studio-cloud attach …`" + ` command and the web link from the output). If it worked and the mcp__studio__new_terminal tool is available, also open a terminal tab in Studio running that ` + "`studio-cloud attach …`" + ` command, so the cloud session is in front of them. If the output says Claude in the sandbox isn't signed in yet, say so in one line, and if mcp__studio__new_terminal is available open a second terminal tab running ` + "`studio-cloud claude-link`" + ` (it asks them to approve in the browser, once; after that every sandbox starts signed in). If it failed, show the error line. Do nothing else.
`

func installCommand() error {
	dir := filepath.Join(os.Getenv("HOME"), ".claude", "commands")
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		dir = filepath.Join(d, "commands")
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	path := filepath.Join(dir, "cloud.md")
	if err := os.WriteFile(path, []byte(cloudCommand), 0o644); err != nil {
		return err
	}
	fmt.Printf("Installed /cloud → %s\nIn a Claude Code session inside a git repository, type /cloud to send the conversation to a sandbox.\n", path)
	return nil
}
