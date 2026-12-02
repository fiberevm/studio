package main

import (
	"context"
	"io"
	"net/http"
	"strings"
	"sync"

	"github.com/gorilla/websocket"

	"github.com/fiberevm/studio/cloud/wire"
)

// conn is one attach connection to a sandbox: several streams (commands, a terminal) over one WebSocket,
// in the frame protocol of the wire package.
type conn struct {
	ws      *websocket.Conn
	writeMu sync.Mutex

	mu       sync.Mutex
	next     uint32
	handlers map[uint32]func(raw []byte)
	global   func(raw []byte) // frames on channel 0
	status   *status
	changed  chan struct{} // closed and replaced at every status
	closed   chan struct{}
}

type status struct {
	State          string `json:"state"`
	StateReason    string `json:"stateReason"`
	AgentConnected bool   `json:"agentConnected"`
}

func dial(ctx context.Context, c *client, sandboxID, kind string) (*conn, error) {
	token, err := c.token(ctx)
	if err != nil {
		return nil, err
	}
	url := "ws" + strings.TrimPrefix(c.server, "http") + "/v1/boxes/" + sandboxID + "/attach?kind=" + kind
	ws, res, err := websocket.DefaultDialer.DialContext(ctx, url, http.Header{"Authorization": {"Bearer " + token}})
	if err != nil {
		if res != nil {
			return nil, failf("Couldn't attach to the sandbox (the server answered %d).", res.StatusCode)
		}
		return nil, failf("Couldn't reach %s: %v", c.server, err)
	}
	ws.SetReadLimit(32 << 20)
	k := &conn{ws: ws, next: 1, handlers: map[uint32]func([]byte){}, changed: make(chan struct{}), closed: make(chan struct{})}
	go k.read()
	return k, nil
}

func (k *conn) read() {
	defer close(k.closed)
	for {
		kind, raw, err := k.ws.ReadMessage()
		if err != nil {
			return
		}
		if kind != websocket.BinaryMessage || len(raw) < 5 {
			continue
		}
		t, channel, _ := wire.Header(raw)
		k.mu.Lock()
		if channel == 0 {
			if t == wire.Status {
				var s status
				if wire.JSON(raw, &s) == nil {
					k.status = &s
					close(k.changed)
					k.changed = make(chan struct{})
				}
			}
			global := k.global
			k.mu.Unlock()
			if global != nil {
				global(raw)
			}
			continue
		}
		h := k.handlers[channel]
		if t == wire.Close {
			delete(k.handlers, channel)
		}
		k.mu.Unlock()
		if h != nil {
			h(raw)
		}
	}
}

func (k *conn) send(t byte, channel uint32, payload any) {
	k.writeMu.Lock()
	defer k.writeMu.Unlock()
	_ = k.ws.WriteMessage(websocket.BinaryMessage, wire.Encode(t, channel, payload))
}

// open reserves a channel for a new stream; frames on it go to handle.
func (k *conn) open(handle func(raw []byte)) uint32 {
	k.mu.Lock()
	defer k.mu.Unlock()
	channel := k.next
	k.next++
	k.handlers[channel] = handle
	return channel
}

// waitAgent returns once the sandbox's agent is connected.
func (k *conn) waitAgent(ctx context.Context) error {
	for {
		k.mu.Lock()
		s, changed := k.status, k.changed
		k.mu.Unlock()
		if s != nil && s.AgentConnected {
			return nil
		}
		select {
		case <-changed:
		case <-k.closed:
			return failf("The connection to the sandbox closed.")
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

func (k *conn) close() { _ = k.ws.Close() }

const (
	stdinWindow = 8 << 20   // the most unacknowledged stdin in flight
	stdinChunk  = 256 << 10 // per frame
)

type execResult struct {
	code   int
	stdout []byte
	stderr []byte
}

func (r execResult) text() string {
	return strings.TrimSpace(strings.TrimSpace(string(r.stderr)) + "\n" + strings.TrimSpace(string(r.stdout)))
}

// exec runs a command in the sandbox with stdin streamed to it, and waits for it to exit. The sandbox
// acknowledges the stdin it has consumed, and no more than stdinWindow is sent ahead of that, so a large
// upload doesn't pile up in a buffer along the way. sent is called as bytes go out; live, when set, gets
// the output as it arrives (and it is then not collected).
func (k *conn) exec(ctx context.Context, argv []string, stdin io.Reader, sent func(n int64), live func(stderr bool, b []byte)) (execResult, error) {
	var (
		mu     sync.Mutex
		cond   = sync.NewCond(&mu)
		acked  int64
		res    = execResult{code: 1}
		failed error
		closed bool
		done   = make(chan struct{})
	)
	finish := func() { // with mu held
		if !closed {
			closed = true
			close(done)
		}
		cond.Broadcast()
	}
	channel := k.open(func(raw []byte) {
		t, _, _ := wire.Header(raw)
		mu.Lock()
		defer mu.Unlock()
		switch t {
		case wire.ExecStdout, wire.ExecStderr:
			if live != nil {
				live(t == wire.ExecStderr, wire.Payload(raw))
			} else if t == wire.ExecStdout {
				res.stdout = append(res.stdout, wire.Payload(raw)...)
			} else {
				res.stderr = append(res.stderr, wire.Payload(raw)...)
			}
		case wire.Ack:
			var a struct {
				Bytes int64 `json:"bytes"`
			}
			_ = wire.JSON(raw, &a)
			acked = a.Bytes
			cond.Broadcast()
		case wire.ExecExit:
			var e struct {
				Code int `json:"code"`
			}
			_ = wire.JSON(raw, &e)
			res.code = e.Code
		case wire.Error:
			var e struct {
				Message string `json:"message"`
			}
			_ = wire.JSON(raw, &e)
			failed = failf("%s", e.Message)
		case wire.Close:
			finish()
		}
	})
	k.send(wire.ExecStart, channel, map[string]any{"argv": argv})

	go func() { // wake the sender if the connection or the caller goes away
		select {
		case <-k.closed:
		case <-ctx.Done():
		case <-done:
		}
		mu.Lock()
		finish()
		mu.Unlock()
	}()

	if stdin != nil {
		buf := make([]byte, stdinChunk)
		var total int64
		for {
			n, err := stdin.Read(buf)
			if n > 0 {
				mu.Lock()
				for total-acked > stdinWindow && !closed {
					cond.Wait()
				}
				stop := closed
				mu.Unlock()
				if stop {
					break
				}
				k.send(wire.ExecStdin, channel, append([]byte(nil), buf[:n]...))
				total += int64(n)
				if sent != nil {
					sent(total)
				}
			}
			if err != nil {
				break
			}
		}
	}
	k.send(wire.ExecStdinEOF, channel, nil)
	<-done
	mu.Lock()
	defer mu.Unlock()
	if failed != nil {
		return res, failed
	}
	if err := ctx.Err(); err != nil {
		return res, err
	}
	select {
	case <-k.closed:
		return res, failf("The connection to the sandbox closed.")
	default:
	}
	return res, nil
}
