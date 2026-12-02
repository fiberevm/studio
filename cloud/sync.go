package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Repo sync: ask sandboxd what the sandbox has, stream
// only the git objects it lacks (a shallow snapshot of HEAD the first time, a thin pack afterwards), then
// apply the uncommitted and untracked files on top. sandboxd does the receiving side (sync-status,
// sync-pack, sync-apply).

type repo struct {
	root, name, branch, head, origin string
}

func git(dir string, args ...string) (string, bool) {
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	out, err := cmd.Output()
	return strings.TrimSpace(string(out)), err == nil
}

var unsafeName = regexp.MustCompile(`[^A-Za-z0-9._-]`)

// repoAt describes the git repository a folder is in.
func repoAt(dir string) (*repo, error) {
	root, ok := git(dir, "rev-parse", "--show-toplevel")
	if !ok {
		return nil, failf("%s is not in a git repository: there is nothing to sync.", dir)
	}
	r := &repo{root: root, name: unsafeName.ReplaceAllString(filepath.Base(root), "-")}
	r.head, _ = git(root, "rev-parse", "HEAD")
	r.branch, _ = git(root, "symbolic-ref", "--short", "-q", "HEAD")
	r.origin, _ = git(root, "remote", "get-url", "origin")
	if r.head == "" || r.head == "HEAD" {
		return nil, failf("This repository has no commits yet. Commit once before sending it to the cloud.")
	}
	return r, nil
}

// link remembers which sandbox a repository was last sent to (.git/studio-cloud.json), so the next
// handoff from it goes to the same one.
type link struct {
	Sandbox string `json:"sandbox"`
	Server  string `json:"server"`
}

func (r *repo) linkPath() string { return filepath.Join(r.root, ".git", "studio-cloud.json") }

func (r *repo) readLink() *link {
	raw, err := os.ReadFile(r.linkPath())
	var l link
	if err != nil || json.Unmarshal(raw, &l) != nil || l.Sandbox == "" {
		return nil
	}
	return &l
}

func (r *repo) writeLink(sandboxID, server string) {
	raw, _ := json.MarshalIndent(link{Sandbox: sandboxID, Server: server}, "", "  ")
	_ = os.WriteFile(r.linkPath(), append(raw, '\n'), 0o644)
}

// run executes a sandboxd command and returns its result; a non-zero exit is not an error here.
func run(ctx context.Context, k *conn, argv []string, stdin io.Reader, sent func(int64)) (execResult, error) {
	return k.exec(ctx, argv, stdin, sent, nil)
}

func lastLine(b []byte) []byte {
	lines := bytes.Split(bytes.TrimSpace(b), []byte("\n"))
	return lines[len(lines)-1]
}

// overlay is a small tar of what git hasn't committed: meta.json, the diff against HEAD, and the untracked
// files.
func (r *repo) overlay() ([]byte, error) {
	tmp, err := os.MkdirTemp("", "studio-cloud-sync-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	env := append(os.Environ(), "COPYFILE_DISABLE=1") // no ._ files from macOS tar

	diff := exec.Command("git", "diff", "--binary", "HEAD")
	diff.Dir = r.root
	patch, err := diff.Output()
	if err != nil {
		return nil, fmt.Errorf("git diff: %w", err)
	}
	if err := os.WriteFile(filepath.Join(tmp, "changes.patch"), patch, 0o600); err != nil {
		return nil, err
	}
	files := []string{"meta.json", "changes.patch"}

	list := exec.Command("git", "ls-files", "--others", "--exclude-standard", "-z")
	list.Dir = r.root
	untracked, _ := list.Output()
	if len(untracked) > 0 {
		tar := exec.Command("tar", "-cf", filepath.Join(tmp, "untracked.tar"), "--null", "-T", "-")
		tar.Dir, tar.Env, tar.Stdin = r.root, env, bytes.NewReader(untracked)
		if out, err := tar.CombinedOutput(); err != nil {
			return nil, failf("Couldn't pack the untracked files: %s", strings.TrimSpace(string(out)))
		}
		files = append(files, "untracked.tar")
	}
	meta, _ := json.Marshal(map[string]any{"repo": r.name, "branch": r.branch, "head": r.head, "originUrl": r.origin})
	if err := os.WriteFile(filepath.Join(tmp, "meta.json"), meta, 0o600); err != nil {
		return nil, err
	}
	tar := exec.Command("tar", append([]string{"-cf", "-"}, files...)...)
	tar.Dir, tar.Env = tmp, env
	return tar.Output()
}

// pack starts git writing the objects the sandbox needs to stdout: everything of one commit (base ""), or
// a thin pack of what is new since base. shallow is where the sandbox's history stops.
func (r *repo) pack(base string, shallow []string) (io.ReadCloser, func() error, error) {
	if base == "" {
		list := exec.Command("git", "rev-list", "--objects", "--max-count=1", r.head)
		list.Dir = r.root
		objects, err := list.StdoutPipe()
		if err != nil {
			return nil, nil, err
		}
		pack := exec.Command("git", "pack-objects", "--stdout", "-q")
		pack.Dir, pack.Stdin = r.root, objects
		out, err := pack.StdoutPipe()
		if err != nil {
			return nil, nil, err
		}
		if err := list.Start(); err != nil {
			return nil, nil, err
		}
		if err := pack.Start(); err != nil {
			return nil, nil, err
		}
		return out, func() error { _ = list.Wait(); return pack.Wait() }, nil
	}
	var revs strings.Builder
	sha := regexp.MustCompile(`^[0-9a-f]{40,64}$`)
	args := []string{"pack-objects", "--stdout", "-q", "--revs", "--thin"}
	for _, s := range shallow {
		if sha.MatchString(s) {
			revs.WriteString("--shallow " + s + "\n")
		}
	}
	if len(shallow) > 0 {
		args = append(args, "--shallow")
	}
	revs.WriteString(r.head + "\n^" + base + "\n")
	pack := exec.Command("git", args...)
	pack.Dir, pack.Stdin = r.root, strings.NewReader(revs.String())
	out, err := pack.StdoutPipe()
	if err != nil {
		return nil, nil, err
	}
	return out, pack.Wait, pack.Start()
}

type pushed struct {
	mode  string // snapshot, incremental, up-to-date
	bytes int64
	dest  string // where the repository is in the sandbox
}

// push brings the sandbox's copy of the repository to what is in the folder now, uncommitted work included.
func push(ctx context.Context, k *conn, r *repo, say func(string)) (pushed, error) {
	st, err := run(ctx, k, []string{"sandboxd", "sync-status", "--repo", r.name}, nil, nil)
	if err != nil {
		return pushed{}, err
	}
	if st.code != 0 {
		return pushed{}, failf("Sync failed: %s", st.text())
	}
	var have struct {
		LocalHead string   `json:"localHead"`
		Shallow   []string `json:"shallow"`
	}
	_ = json.Unmarshal(lastLine(st.stdout), &have)

	mode, base := "snapshot", ""
	switch {
	case have.LocalHead == r.head:
		mode = "up-to-date"
	case have.LocalHead != "":
		_, known := git(r.root, "cat-file", "-e", have.LocalHead+"^{commit}")
		if _, ancestor := git(r.root, "merge-base", "--is-ancestor", have.LocalHead, r.head); known && ancestor {
			mode, base = "incremental", have.LocalHead
		}
	}

	var total int64
	send := func(mode, base string) (execResult, error) {
		stream, wait, err := r.pack(base, have.Shallow)
		if err != nil {
			return execResult{}, err
		}
		defer stream.Close()
		argv := []string{"sandboxd", "sync-pack", "--repo", r.name, "--head", r.head}
		if mode == "snapshot" {
			argv = append(argv, "--shallow")
		}
		started := time.Now()
		res, err := run(ctx, k, argv, stream, func(n int64) {
			total = n
			mib := float64(n) / (1 << 20)
			say(fmt.Sprintf("Sending %s: %.1f MiB · %.0f MiB/s", map[string]string{"snapshot": "a snapshot", "incremental": "changes"}[mode], mib, mib/max(time.Since(started).Seconds(), 0.001)))
		})
		_ = wait()
		return res, err
	}
	if mode != "up-to-date" {
		res, err := send(mode, base)
		// A thin pack can still lean on objects the sandbox lacks; a full snapshot of HEAD always works.
		if err == nil && res.code != 0 && mode == "incremental" && regexp.MustCompile(`(?i)index-pack|unresolved delta|missing`).MatchString(res.text()) {
			mode = "snapshot"
			res, err = send(mode, "")
		}
		if err != nil {
			return pushed{}, err
		}
		if res.code != 0 {
			return pushed{}, failf("Sync failed: %s", res.text())
		}
	}

	say("Applying uncommitted changes…")
	overlay, err := r.overlay()
	if err != nil {
		return pushed{}, err
	}
	ap, err := run(ctx, k, []string{"sandboxd", "sync-apply"}, bytes.NewReader(overlay), nil)
	if err != nil {
		return pushed{}, err
	}
	if ap.code != 0 {
		return pushed{}, failf("Sync failed: %s", ap.text())
	}
	var applied struct {
		Dest string `json:"dest"`
	}
	_ = json.Unmarshal(lastLine(ap.stdout), &applied)
	if applied.Dest == "" {
		return pushed{}, failf("Sync failed: the sandbox didn't say where it put the repository (%s).", ap.text())
	}
	return pushed{mode: mode, bytes: total + int64(len(overlay)), dest: applied.Dest}, nil
}
