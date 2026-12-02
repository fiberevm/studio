package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

// sandbox is a sandbox as the server's API shows it.
type sandbox struct {
	ID             string `json:"id"`
	Name           string `json:"name"`
	Provider       string `json:"provider"`
	Size           string `json:"size"`
	State          string `json:"state"`
	StateReason    string `json:"state_reason"`
	AgentConnected bool   `json:"agent_connected"`
}

// client talks to Studio's server as the signed-in user: Studio's own account when the app is running and
// signed in, otherwise the one `studio-cloud login` saved.
type client struct {
	server string
	token  func(ctx context.Context) (string, error)
}

func newClient(ctx context.Context) (*client, error) {
	if os.Getenv("STUDIO_SERVER_URL") == "" { // an explicit server means our own sign-in to it
		if _, server, err := studioToken(ctx); err == nil && server != "" {
			return &client{server: strings.TrimRight(server, "/"), token: func(ctx context.Context) (string, error) {
				token, _, err := studioToken(ctx)
				if err != nil {
					return "", failf("Studio is no longer signed in: %v", err)
				}
				return token, nil
			}}, nil
		}
	}
	c, err := loadCredentials()
	if err != nil {
		return nil, failf("Not signed in. Sign in to Studio (Settings → Account), or run `studio-cloud login`.")
	}
	return &client{server: c.Server, token: c.token}, nil
}

// call makes an API request as the signed-in user. A reply that isn't 2xx becomes the server's message.
func (c *client) call(ctx context.Context, method, path string, body, out any) error {
	token, err := c.token(ctx)
	if err != nil {
		return err
	}
	var payload io.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		payload = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.server+path, payload)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return failf("Couldn't reach %s: %v", c.server, err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(res.Body, 8<<20))
	if res.StatusCode >= 300 {
		var e struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(raw, &e)
		if e.Message == "" {
			e.Message = fmt.Sprintf("the server answered %d", res.StatusCode)
		}
		return failf("%s", e.Message)
	}
	if out != nil && len(raw) > 0 {
		return json.Unmarshal(raw, out)
	}
	return nil
}

func (c *client) sandboxes(ctx context.Context) ([]sandbox, error) {
	var out struct {
		Boxes []sandbox `json:"boxes"`
	}
	if err := c.call(ctx, "GET", "/v1/boxes", nil, &out); err != nil {
		return nil, err
	}
	// deleted sandboxes stay in the account's history (the dashboard shows them): not here
	kept := out.Boxes[:0]
	for _, s := range out.Boxes {
		if s.State != "deleted" {
			kept = append(kept, s)
		}
	}
	return kept, nil
}

// find returns the sandbox with this id or name.
func (c *client) find(ctx context.Context, ref string) (sandbox, error) {
	all, err := c.sandboxes(ctx)
	if err != nil {
		return sandbox{}, err
	}
	for _, s := range all {
		if s.ID == ref || s.Name == ref {
			return s, nil
		}
	}
	return sandbox{}, failf("No sandbox called %s. `studio-cloud ls` lists yours.", ref)
}

// waitRunning starts a stopped sandbox and waits until the agent inside answers.
func (c *client) waitRunning(ctx context.Context, s sandbox, say func(string)) (sandbox, error) {
	if s.State == "stopped" || s.State == "error" {
		if err := c.call(ctx, "POST", "/v1/boxes/"+s.ID+"/start", nil, &s); err != nil {
			return s, err
		}
	}
	deadline := time.Now().Add(25 * time.Minute) // the first sandbox on an account builds its base image
	last := ""
	for {
		if s.State == "running" && s.AgentConnected {
			return s, nil
		}
		if s.State == "error" {
			return s, failf("%s couldn't start: %s", s.Name, s.StateReason)
		}
		line := s.State
		if s.StateReason != "" {
			line += " · " + s.StateReason
		}
		if line != last {
			last = line
			say(s.Name + ": " + line)
		}
		if time.Now().After(deadline) {
			return s, failf("%s still wasn't running after 25 minutes (%s).", s.Name, s.State)
		}
		select {
		case <-ctx.Done():
			return s, ctx.Err()
		case <-time.After(time.Second):
		}
		next, err := c.find(ctx, s.ID)
		if err != nil {
			return s, err
		}
		s = next
	}
}

// progress prints one status line to stderr, replacing the last one when stderr is a terminal. In JSON mode
// (for Studio, which draws the steps itself) every change is a line of JSON on stdout instead.
type progress struct {
	tty   bool
	json  bool
	stage string
	start time.Time
}

func newProgress() *progress {
	info, _ := os.Stderr.Stat()
	return &progress{tty: info != nil && info.Mode()&os.ModeCharDevice != 0, start: time.Now()}
}

func (p *progress) emit(v map[string]any) {
	line, _ := json.Marshal(v)
	fmt.Println(string(line))
}

// step says which part of the work has begun: sandbox, sync, conversation.
func (p *progress) step(stage, line string) {
	p.stage = stage
	p.set(line)
}

func (p *progress) set(line string) {
	if p.json {
		p.emit(map[string]any{"step": p.stage, "text": line})
		return
	}
	if p.tty {
		fmt.Fprintf(os.Stderr, "\r\x1b[2K%s", line)
	} else {
		fmt.Fprintln(os.Stderr, line)
	}
}

func (p *progress) done(line string) {
	if p.json {
		return // the caller reports the result
	}
	if p.tty {
		fmt.Fprint(os.Stderr, "\r\x1b[2K")
	}
	fmt.Fprintln(os.Stderr, line)
}

func (p *progress) elapsed() string {
	return strings.TrimSuffix(time.Since(p.start).Round(100*time.Millisecond).String(), "0s")
}
