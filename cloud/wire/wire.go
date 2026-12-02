// Package wire is the frame format spoken between sandboxd (the agent inside a sandbox), Studio's server,
// and the clients attached to a sandbox (studio-cloud here, the dashboard's terminal). The server relays
// frames between a client and the agent.
//
// A frame is [type: u8][channel: u32 big-endian][payload]. Control frames carry JSON, data frames raw
// bytes. Channel 0 is the sandbox-wide channel (status, URLs to open, ports); every other channel is one
// stream (a terminal, a command, a TCP connection), numbered by whoever opened it.
package wire

import (
	"encoding/binary"
	"encoding/json"
	"errors"
)

const (
	// client → agent: open a stream
	PtyOpen   byte = 1 // json PtyOpen
	ExecStart byte = 2 // json
	TCPOpen   byte = 3 // json {port}
	// both directions on an open channel
	PtyData      byte = 10 // raw
	PtyResize    byte = 11 // json {cols, rows}
	ExecStdin    byte = 12 // raw
	ExecStdinEOF byte = 13 // empty
	ExecStdout   byte = 14 // raw
	ExecStderr   byte = 15 // raw
	ExecExit     byte = 16 // json {code}
	TCPData      byte = 17 // raw
	Close        byte = 18 // json {reason?}: closes any channel
	Opened       byte = 19 // json: the agent acknowledges an open
	Error        byte = 20 // json {message}
	Ack          byte = 21 // json {bytes}: stdin the agent has consumed (flow control)
	// channel 0
	Status  byte = 30 // json
	OpenURL byte = 31 // json {url}
	Notify  byte = 32 // json {title?, body}
	Port    byte = 33 // json {port, open}
	Clients byte = 34 // json {count}, server → agent
	Ping    byte = 35 // json {t}
	Pong    byte = 36 // json {t}
	Hello   byte = 37 // json: the agent's first frame
	Config  byte = 38 // json: server → agent, refreshed tokens
	// Reverse tunnels (sandbox → the user's machine). A client registers a port on channel 0; when something
	// in the sandbox connects to it, the agent opens a channel with RTCPOpen and the server hands it to the
	// client that registered. Data then flows as TCPData / Close.
	RevListen   byte = 40 // json {port, localPort, bindLocalhost?, sshAgent?, listenerId?}
	RevUnlisten byte = 41 // json {port, listenerId?}
	RTCPOpen    byte = 42 // json {port, localPort, listenerId}
	RevResult   byte = 43 // json {port, ok, message?, listenerId?}: agent → the client that registered
	// The sandbox asks the user's machine for secrets; the server routes the request to one client.
	SecretRequest  byte = 44 // json {requestId, names, reason?}
	SecretResponse byte = 45 // json {requestId, values?, denied?, notFound?, message?}
)

// AgentChannelBase: channels opened from the agent's side use the high half of the numbers, so they never
// collide with the ones a client picks.
const AgentChannelBase uint32 = 0x80000000

const headerSize = 5

// Opens reports whether a frame type opens a stream.
func Opens(t byte) bool { return t == PtyOpen || t == ExecStart || t == TCPOpen }

// Encode builds a frame. payload may be nil, []byte (sent as is), a string, or anything else (sent as JSON).
func Encode(t byte, channel uint32, payload any) []byte {
	var body []byte
	switch p := payload.(type) {
	case nil:
	case []byte:
		body = p
	case string:
		body = []byte(p)
	default:
		body, _ = json.Marshal(p)
	}
	out := make([]byte, headerSize+len(body))
	out[0] = t
	binary.BigEndian.PutUint32(out[1:], channel)
	copy(out[headerSize:], body)
	return out
}

var ErrShortFrame = errors.New("wire: short frame")

// Header returns a frame's type and channel.
func Header(raw []byte) (t byte, channel uint32, err error) {
	if len(raw) < headerSize {
		return 0, 0, ErrShortFrame
	}
	return raw[0], binary.BigEndian.Uint32(raw[1:]), nil
}

// Payload is the frame without its header. The frame must be at least a header long.
func Payload(raw []byte) []byte { return raw[headerSize:] }

// JSON decodes a control frame's payload into v. An empty payload leaves v as it is.
func JSON(raw []byte, v any) error {
	if len(raw) <= headerSize {
		return nil
	}
	return json.Unmarshal(raw[headerSize:], v)
}

// WithChannel returns a copy of the frame on another channel. (A copy: the same frame may be going to
// several connections.)
func WithChannel(raw []byte, channel uint32) []byte {
	out := make([]byte, len(raw))
	copy(out, raw)
	binary.BigEndian.PutUint32(out[1:], channel)
	return out
}
