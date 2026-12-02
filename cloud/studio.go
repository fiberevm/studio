package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"time"
)

// When Studio is running, studio-cloud is signed in as whoever Studio is: it asks the app for an access
// token over the app's local control port (the same one Studio's MCP server uses), so there is one sign-in,
// in Settings → Account, and the app is the only one refreshing it.

type studioControl struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
}

func studioControlFile() string {
	if f := os.Getenv("STUDIO_CONTROL_FILE"); f != "" {
		return f
	}
	return filepath.Join(os.Getenv("HOME"), "Library", "Application Support", "Studio", "control-dev.local.studio.json")
}

// studioToken asks the running Studio for an access token and the server it is signed in to.
func studioToken(ctx context.Context) (token, server string, err error) {
	raw, err := os.ReadFile(studioControlFile())
	if err != nil {
		return "", "", err
	}
	var control studioControl
	if err := json.Unmarshal(raw, &control); err != nil || control.Port == 0 {
		return "", "", fmt.Errorf("unreadable control file")
	}
	conn, err := (&net.Dialer{Timeout: 2 * time.Second}).DialContext(ctx, "tcp", fmt.Sprintf("127.0.0.1:%d", control.Port))
	if err != nil {
		return "", "", err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(30 * time.Second)) // the app may have to refresh the token first
	request, _ := json.Marshal(map[string]any{"token": control.Token, "method": "cloud_token", "params": map[string]any{}})
	if _, err := conn.Write(append(request, '\n')); err != nil {
		return "", "", err
	}
	line, err := bufio.NewReaderSize(conn, 64<<10).ReadBytes('\n')
	if err != nil {
		return "", "", err
	}
	var reply struct {
		OK     bool   `json:"ok"`
		Error  string `json:"error"`
		Result struct {
			Token  string `json:"token"`
			Server string `json:"server"`
		} `json:"result"`
	}
	if err := json.Unmarshal(line, &reply); err != nil {
		return "", "", err
	}
	if !reply.OK || reply.Result.Token == "" {
		return "", "", fmt.Errorf("%s", reply.Error)
	}
	return reply.Result.Token, reply.Result.Server, nil
}
