package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// Handoff moves a Claude Code session from this machine into a sandbox: the repository is synced, the
// conversation's transcript (and its subagents') is uploaded with the repository's path rewritten, and
// Claude in the sandbox is restarted with `claude --resume` in the matching folder. sandboxd's `handoff-receive` is the other end.

var sessionID = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func projectsDir() string {
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		return filepath.Join(d, "projects")
	}
	return filepath.Join(os.Getenv("HOME"), ".claude", "projects")
}

// findSession returns a session's transcript: the one named, or the most recent for this folder.
func findSession(id string) (string, string, error) {
	projects := projectsDir()
	if id != "" {
		if !sessionID.MatchString(id) {
			return "", "", failf("%q isn't a Claude Code session id.", id)
		}
		// Claude may still be writing the transcript when /cloud runs: give it a moment
		for range 25 {
			matches, _ := filepath.Glob(filepath.Join(projects, "*", id+".jsonl"))
			if len(matches) > 0 {
				return id, matches[0], nil
			}
			time.Sleep(200 * time.Millisecond)
		}
		return "", "", failf("Session %s has no saved conversation yet, so there's nothing to hand off. Chat first, then run /cloud.", id[:8])
	}
	cwd, _ := os.Getwd()
	dir := filepath.Join(projects, regexp.MustCompile(`[^a-zA-Z0-9]`).ReplaceAllString(cwd, "-"))
	entries, _ := os.ReadDir(dir)
	type candidate struct {
		id   string
		when time.Time
	}
	var found []candidate
	for _, e := range entries {
		name := strings.TrimSuffix(e.Name(), ".jsonl")
		if info, err := e.Info(); err == nil && name != e.Name() && sessionID.MatchString(name) {
			found = append(found, candidate{name, info.ModTime()})
		}
	}
	if len(found) == 0 {
		return "", "", failf("No Claude Code sessions found for %s. Run this from the folder where you use Claude, or pass --session <id>.", cwd)
	}
	sort.Slice(found, func(i, j int) bool { return found[i].when.After(found[j].when) })
	return found[0].id, filepath.Join(dir, found[0].id+".jsonl"), nil
}

// sessionCwd is the folder the session was started in, which every transcript line records.
func sessionCwd(transcript string) string {
	f, err := os.Open(transcript)
	if err == nil {
		defer f.Close()
		lines := bufio.NewScanner(f)
		lines.Buffer(make([]byte, 1<<20), 64<<20)
		for lines.Scan() {
			if !bytes.Contains(lines.Bytes(), []byte(`"cwd"`)) {
				continue
			}
			var line struct {
				Cwd string `json:"cwd"`
			}
			if json.Unmarshal(lines.Bytes(), &line) == nil && line.Cwd != "" {
				return line.Cwd
			}
		}
	}
	cwd, _ := os.Getwd()
	return cwd
}

// transcriptTar packs the session's transcript and its subagents' with the repository's local path
// replaced by where it is in the sandbox.
func transcriptTar(id, transcript, localRoot, sandboxRoot string) ([]byte, error) {
	tmp, err := os.MkdirTemp("", "studio-cloud-handoff-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	rewrite := func(b []byte) []byte { return bytes.ReplaceAll(b, []byte(localRoot), []byte(sandboxRoot)) }
	copyFile := func(from, to string, text bool) error {
		b, err := os.ReadFile(from)
		if err != nil {
			return err
		}
		if text {
			b = rewrite(b)
		}
		if err := os.MkdirAll(filepath.Dir(to), 0o700); err != nil {
			return err
		}
		return os.WriteFile(to, b, 0o600)
	}
	if err := copyFile(transcript, filepath.Join(tmp, id+".jsonl"), true); err != nil {
		return nil, err
	}
	files := []string{id + ".jsonl"}
	base := filepath.Dir(transcript)
	extra := filepath.Join(base, id) // subagent transcripts and tool results live next to the transcript
	if info, err := os.Stat(extra); err == nil && info.IsDir() {
		err := filepath.WalkDir(extra, func(path string, d os.DirEntry, err error) error {
			if err != nil || !d.Type().IsRegular() {
				return err
			}
			rel, _ := filepath.Rel(base, path)
			text := strings.HasSuffix(path, ".jsonl") || strings.HasSuffix(path, ".json")
			return copyFile(path, filepath.Join(tmp, rel), text)
		})
		if err != nil {
			return nil, err
		}
		files = append(files, id)
	}
	tar := exec.Command("tar", append([]string{"-cf", "-"}, files...)...)
	tar.Dir, tar.Env = tmp, append(os.Environ(), "COPYFILE_DISABLE=1")
	return tar.Output()
}

type handoffOptions struct {
	session  string // a session id; empty is the most recent in this folder
	sandbox  string // a sandbox to use; empty is the repository's, or a new one
	provider string
	json     bool // progress and the result as lines of JSON on stdout
	// mcp is the MCP servers to give the sandbox's Claude, by name; nil is every one that can go (the
	// account's enabled ones, and this machine's that work from a sandbox).
	mcp *[]string
}

func handoff(ctx context.Context, c *client, opts handoffOptions) (sandbox, error) {
	id, transcript, err := findSession(opts.session)
	if err != nil {
		return sandbox{}, err
	}
	cwd := sessionCwd(transcript)
	r, err := repoAt(cwd)
	if err != nil {
		return sandbox{}, err
	}
	p := newProgress()
	p.json = opts.json
	p.step("sandbox", fmt.Sprintf("Sending session %s (%s) to the cloud…", id[:8], r.name))

	// the sandbox: the one named, the one this repository went to last time, or a new one
	var s sandbox
	switch l := r.readLink(); {
	case opts.sandbox != "":
		s, err = c.find(ctx, opts.sandbox)
	case l != nil && l.Server == c.server:
		if s, err = c.find(ctx, l.Sandbox); err != nil {
			s, err = sandbox{}, nil // deleted since: make a new one
		}
	}
	if err != nil {
		return sandbox{}, err
	}
	// the MCP servers that go along: this machine's are added to the account first
	servers, err := pushMCP(ctx, c, cwd, opts.mcp)
	if err != nil {
		return sandbox{}, err
	}
	if len(servers) > 0 {
		p.set("MCP servers: " + strings.Join(servers, ", "))
	}
	if s.ID != "" {
		// an existing sandbox takes them the next time it starts
		_ = c.call(ctx, "PUT", "/v1/boxes/"+s.ID+"/mcp", map[string]any{"mcp": servers}, nil)
	}
	if s.ID == "" {
		p.set("Creating a sandbox…")
		body := map[string]any{"name": truncateName(r.name + "-" + randomToken(3)), "mcp": servers}
		if opts.provider != "" {
			body["provider"] = opts.provider
		}
		if err := c.call(ctx, "POST", "/v1/boxes", body, &s); err != nil {
			return sandbox{}, err
		}
	}
	if s, err = c.waitRunning(ctx, s, p.set); err != nil {
		return s, err
	}

	k, err := dial(ctx, c, s.ID, "cli")
	if err != nil {
		return s, err
	}
	defer k.close()
	if err := k.waitAgent(ctx); err != nil {
		return s, err
	}
	p.step("sync", "Syncing the repository…")
	sent, err := push(ctx, k, r, p.set)
	if err != nil {
		return s, err
	}
	r.writeLink(s.ID, c.server)
	rel, _ := filepath.Rel(r.root, cwd)
	target := filepath.Join(sent.dest, rel)

	p.step("conversation", "Uploading the conversation…")
	tar, err := transcriptTar(id, transcript, r.root, sent.dest)
	if err != nil {
		return s, err
	}
	res, err := run(ctx, k, []string{"sandboxd", "handoff-receive", "--session", id, "--cwd", target}, bytes.NewReader(tar), nil)
	if err != nil {
		return s, err
	}
	if res.code != 0 {
		return s, failf("The handoff failed: %s", res.text())
	}
	p.done(fmt.Sprintf("Session %s is now running in %s (%s) · repository %s, conversation %d KiB · %s",
		id[:8], s.Name, target, sent.mode, len(tar)/1024, p.elapsed()))
	return s, nil
}

func truncateName(s string) string {
	s = strings.ToLower(regexp.MustCompile(`[^A-Za-z0-9-]`).ReplaceAllString(s, "-"))
	if len(s) > 60 {
		s = s[:60]
	}
	return s
}
