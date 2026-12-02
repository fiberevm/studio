package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// Signing in, the same way Studio does (Sources/Studio/Account.swift): listen on a loopback port, open the browser at
// /auth/login with a PKCE challenge, and trade the code that comes back for tokens.

type credentials struct {
	Server       string `json:"server"`
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	Email        string `json:"email"`
}

// userError is a failure to show as it is.
type userError struct{ message string }

func (e userError) Error() string { return e.message }

func failf(format string, a ...any) error { return userError{fmt.Sprintf(format, a...)} }

func serverURL() string {
	if s := os.Getenv("STUDIO_SERVER_URL"); s != "" {
		return strings.TrimRight(s, "/")
	}
	return "https://api.getstudio.dev"
}

func credentialsPath() string {
	dir, err := os.UserConfigDir()
	if err != nil {
		dir = filepath.Join(os.Getenv("HOME"), ".config")
	}
	return filepath.Join(dir, "studio-cloud", "credentials.json")
}

func loadCredentials() (*credentials, error) {
	raw, err := os.ReadFile(credentialsPath())
	var c credentials
	if err != nil || json.Unmarshal(raw, &c) != nil || c.RefreshToken == "" || c.Server != serverURL() {
		return nil, failf("Not signed in to %s. Run `studio-cloud login`.", serverURL())
	}
	return &c, nil
}

func saveCredentials(c *credentials) error {
	path := credentialsPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, _ := json.MarshalIndent(c, "", "  ")
	return os.WriteFile(path, raw, 0o600)
}

// expires reads when an access token runs out. Only to decide when to refresh: the server checks the token.
func expires(token string) time.Time {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return time.Time{}
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	var claims struct {
		Exp int64 `json:"exp"`
	}
	if err != nil || json.Unmarshal(raw, &claims) != nil {
		return time.Time{}
	}
	return time.Unix(claims.Exp, 0)
}

type tokenReply struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	User         struct {
		Email string `json:"email"`
	} `json:"user"`
	Message string `json:"message"`
}

func postJSON(ctx context.Context, url string, body, out any) (int, error) {
	raw, _ := json.Marshal(body)
	req, err := http.NewRequestWithContext(ctx, "POST", url, bytes.NewReader(raw))
	if err != nil {
		return 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, failf("Couldn't reach %s: %v", serverURL(), err)
	}
	defer res.Body.Close()
	reply, _ := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	_ = json.Unmarshal(reply, out)
	return res.StatusCode, nil
}

// token returns an access token good for at least a minute, refreshing it when it isn't.
func (c *credentials) token(ctx context.Context) (string, error) {
	if time.Until(expires(c.AccessToken)) > time.Minute {
		return c.AccessToken, nil
	}
	var reply tokenReply
	status, err := postJSON(ctx, c.Server+"/auth/refresh", map[string]string{"refresh_token": c.RefreshToken}, &reply)
	if err != nil {
		return "", err
	}
	if status == http.StatusUnauthorized {
		return "", failf("Your session has ended. Run `studio-cloud login`.")
	}
	if status != http.StatusOK || reply.AccessToken == "" {
		return "", failf("Couldn't refresh your session (%d %s).", status, reply.Message)
	}
	c.AccessToken, c.RefreshToken = reply.AccessToken, reply.RefreshToken
	return c.AccessToken, saveCredentials(c)
}

func randomToken(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func login(ctx context.Context) error {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	verifier, state := randomToken(32), randomToken(16)
	sum := sha256.Sum256([]byte(verifier))
	q := url.Values{
		"port": {fmt.Sprint(listener.Addr().(*net.TCPAddr).Port)}, "state": {state},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])},
	}
	link := serverURL() + "/auth/login?" + q.Encode()

	type result struct{ code, err string }
	done := make(chan result, 1)
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/callback" || r.URL.Query().Get("state") != state {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		fmt.Fprint(w, "<!doctype html><title>Studio</title><p>Go back to your terminal. You can close this tab.</p>")
		select {
		case done <- result{r.URL.Query().Get("code"), r.URL.Query().Get("error_description")}:
		default:
		}
	})}
	go func() { _ = srv.Serve(listener) }()
	defer srv.Close()

	fmt.Fprintf(os.Stderr, "Opening your browser to sign in. If it doesn't open, go to:\n  %s\n", link)
	_ = exec.Command("open", link).Start()
	var got result
	select {
	case got = <-done:
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(10 * time.Minute):
		return failf("Sign-in timed out.")
	}
	if got.code == "" {
		return failf("Sign-in didn't finish: %s", got.err)
	}
	var reply tokenReply
	status, err := postJSON(ctx, serverURL()+"/auth/token", map[string]string{"code": got.code, "code_verifier": verifier}, &reply)
	if err != nil {
		return err
	}
	if status != http.StatusOK || reply.AccessToken == "" {
		return failf("Sign-in didn't finish (%d %s).", status, reply.Message)
	}
	c := &credentials{Server: serverURL(), AccessToken: reply.AccessToken, RefreshToken: reply.RefreshToken, Email: reply.User.Email}
	if err := saveCredentials(c); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "Signed in as %s.\n", c.Email)
	return nil
}
