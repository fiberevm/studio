package main

import (
	"context"
	"encoding/json"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// MCP servers for a sandbox come from two places: the ones the user connected in the dashboard (the
// account's), and the ones Claude Code has on this machine. Of the local ones, those that can work from
// a sandbox are pushed to the account when a session is sent to the cloud: a remote server (HTTP or SSE)
// that isn't on this machine or its network, or a command that a sandbox has too (npx, uvx, bunx). A
// server that is a program on this machine can't follow.

// mcpConfig is a server as Claude Code keeps it (~/.claude.json, mcpServers).
type mcpConfig struct {
	Type    string            `json:"type,omitempty"`
	URL     string            `json:"url,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
	Command string            `json:"command,omitempty"`
	Args    []string          `json:"args,omitempty"`
	Env     map[string]string `json:"env,omitempty"`
}

// mcpChoice is one server the user can send along with a session.
type mcpChoice struct {
	Name      string `json:"name"`
	Transport string `json:"transport"` // http, sse, stdio
	// Where it is now: "mac" (only on this machine), "cloud" (in the account), "both".
	Where   string `json:"where"`
	Summary string `json:"summary"` // the URL's host, or the command line
	// Pushable: it can work in a sandbox. Reason says why not.
	Pushable bool   `json:"pushable"`
	Reason   string `json:"reason,omitempty"`
	// Default: ticked unless the user says otherwise.
	Default bool `json:"default"`

	config *mcpConfig // the local configuration, to push
}

var mcpName = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// cloudCommands are the launchers a sandbox has as well (its image has Node and Python, and bun on demand).
var cloudCommands = map[string]bool{"npx": true, "bunx": true, "uvx": true, "pnpx": true, "pipx": true}

func (c *mcpConfig) transport() string {
	switch {
	case c.Type == "http" || c.Type == "sse":
		return c.Type
	case c.URL != "" && c.Command == "":
		return "http"
	}
	return "stdio"
}

// pushable says whether a local server can work from a sandbox, and why not when it can't.
func (c *mcpConfig) pushable() (bool, string) {
	if c.transport() != "stdio" {
		u, err := url.Parse(c.URL)
		if err != nil || u.Host == "" {
			return false, "its URL can't be read"
		}
		host := strings.ToLower(u.Hostname())
		ip := net.ParseIP(host)
		if host == "localhost" || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".localhost") ||
			(ip != nil && (ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast())) {
			return false, "it runs on this Mac or its network"
		}
		return true, ""
	}
	if c.Command == "" {
		return false, "it has no command"
	}
	if !cloudCommands[filepath.Base(c.Command)] {
		return false, "it is a program on this Mac (" + filepath.Base(c.Command) + ")"
	}
	return true, ""
}

func (c *mcpConfig) summary() string {
	if c.transport() != "stdio" {
		if u, err := url.Parse(c.URL); err == nil {
			return u.Host + u.Path
		}
		return ""
	}
	return strings.TrimSpace(filepath.Base(c.Command) + " " + strings.Join(c.Args, " "))
}

// localMCP reads the servers Claude Code has for a folder: the user's own, and the ones added for that
// project. (A repository's .mcp.json goes along with the repository.)
func localMCP(cwd string) map[string]*mcpConfig {
	path := filepath.Join(os.Getenv("HOME"), ".claude.json")
	if d := os.Getenv("CLAUDE_CONFIG_DIR"); d != "" {
		path = filepath.Join(d, ".claude.json")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var file struct {
		Servers  map[string]*mcpConfig `json:"mcpServers"`
		Projects map[string]struct {
			Servers map[string]*mcpConfig `json:"mcpServers"`
		} `json:"projects"`
	}
	if json.Unmarshal(raw, &file) != nil {
		return nil
	}
	out := map[string]*mcpConfig{}
	add := func(servers map[string]*mcpConfig) {
		for name, c := range servers {
			// "studio" is Studio's own server for this app: it has no meaning in a sandbox
			if c != nil && mcpName.MatchString(name) && name != "studio" {
				out[name] = c
			}
		}
	}
	add(file.Servers)
	root, _ := git(cwd, "rev-parse", "--show-toplevel")
	for _, dir := range []string{root, cwd} {
		if p, ok := file.Projects[dir]; ok && dir != "" {
			add(p.Servers)
		}
	}
	return out
}

type cloudMCP struct {
	Name      string `json:"name"`
	Transport string `json:"transport"`
	URL       string `json:"url"`
	Command   string `json:"command"`
	Args      []string
	Enabled   bool `json:"enabled"`
}

// mcpChoices lists every server that could go with a session from this folder: the account's and this
// machine's, by name.
func mcpChoices(ctx context.Context, c *client, cwd string) ([]mcpChoice, error) {
	var account struct {
		Servers []cloudMCP `json:"servers"`
	}
	if err := c.call(ctx, "GET", "/v1/mcp", nil, &account); err != nil {
		return nil, err
	}
	byName := map[string]*mcpChoice{}
	for _, s := range account.Servers {
		summary := strings.TrimPrefix(strings.TrimPrefix(s.URL, "https://"), "http://")
		if s.Transport == "stdio" {
			summary = strings.TrimSpace(s.Command + " " + strings.Join(s.Args, " "))
		}
		byName[s.Name] = &mcpChoice{Name: s.Name, Transport: s.Transport, Where: "cloud", Summary: summary, Pushable: true, Default: s.Enabled}
	}
	for name, cfg := range localMCP(cwd) {
		ok, reason := cfg.pushable()
		if existing := byName[name]; existing != nil {
			// in the account already: this machine's copy refreshes it if it can
			existing.Where = "both"
			if ok {
				existing.config = cfg
			}
			continue
		}
		byName[name] = &mcpChoice{Name: name, Transport: cfg.transport(), Where: "mac", Summary: cfg.summary(), Pushable: ok, Reason: reason, Default: ok, config: cfg}
	}
	out := make([]mcpChoice, 0, len(byName))
	for _, choice := range byName {
		out = append(out, *choice)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out, nil
}

// pushMCP makes sure the chosen servers are in the account (uploading this machine's), and returns the
// names a sandbox should get. chosen nil means the defaults: everything that can go.
func pushMCP(ctx context.Context, c *client, cwd string, chosen *[]string) ([]string, error) {
	choices, err := mcpChoices(ctx, c, cwd)
	if err != nil {
		return nil, err
	}
	want := func(ch mcpChoice) bool {
		if chosen == nil {
			return ch.Default
		}
		for _, name := range *chosen {
			if name == ch.Name {
				return true
			}
		}
		return false
	}
	names := []string{}
	for _, ch := range choices {
		if !want(ch) || !ch.Pushable {
			continue
		}
		if ch.config != nil {
			body := map[string]any{"transport": ch.config.transport(), "source": "studio"}
			if ch.config.transport() == "stdio" {
				body["command"], body["args"], body["env"] = filepath.Base(ch.config.Command), ch.config.Args, nonEmpty(ch.config.Env)
			} else {
				body["url"], body["headers"] = ch.config.URL, nonEmpty(ch.config.Headers)
			}
			if err := c.call(ctx, "PUT", "/v1/mcp/"+ch.Name, body, nil); err != nil {
				return nil, failf("Couldn't add the MCP server %s to your account: %v", ch.Name, err)
			}
		}
		names = append(names, ch.Name)
	}
	return names, nil
}

func nonEmpty(m map[string]string) map[string]string {
	out := map[string]string{}
	for k, v := range m {
		if v != "" {
			out[k] = v
		}
	}
	return out
}
