package main

import (
	"context"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"hiddenlink/engine/internal/control"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
	"hiddenlink/engine/internal/tunnel"
)

const (
	statsInterval = time.Second

	logWindow = 10 * time.Second
	maxLogs   = 20 // in each window
)

type helloMessage struct {
	T       string `json:"t"`
	Version string `json:"version"`
}

var hello = helloMessage{T: "hello", Version: "1"}

type stateMessage struct {
	T     string        `json:"t"`
	State link.State    `json:"state"`
	Addr  string        `json:"addr"`
	UDP   socks.UDPMode `json:"udp"`
	RTT   int64         `json:"rtt_ms"`
	Msg   string        `json:"msg"`
}

// listeningMessage says where the phone can connect to.
type listeningMessage struct {
	T    string `json:"t"`
	Port uint16 `json:"port"`
}

type statsMessage struct {
	T    string `json:"t"`
	Up   uint64 `json:"up"`
	Down uint64 `json:"down"`
	TCP  int64  `json:"tcp"`
	UDP  int64  `json:"udp"`
}

type logMessage struct {
	T     string `json:"t"`
	Level string `json:"lvl"`
	Msg   string `json:"msg"`
}

// outbox sends messages to the app without making anybody wait. An app that is
// too slow misses old states and some of the logs.
type outbox struct {
	conn      *control.Conn
	stats     *tunnel.Stats
	withStats atomic.Bool

	ports  chan listeningMessage
	states chan stateMessage
	logs   chan logMessage

	mu          sync.Mutex
	windowStart time.Time
	logged      int // since windowStart
}

func newOutbox(conn *control.Conn, stats *tunnel.Stats) *outbox {
	return &outbox{
		conn:   conn,
		stats:  stats,
		ports:  make(chan listeningMessage, 1),
		states: make(chan stateMessage, 16),
		logs:   make(chan logMessage, maxLogs),
	}
}

// run writes until ctx ends or the app is gone.
func (o *outbox) run(ctx context.Context) {
	tick := time.NewTicker(statsInterval)
	defer tick.Stop()
	var last statsMessage
	for {
		var next any
		select {
		case next = <-o.ports:
		case next = <-o.states:
		case next = <-o.logs:
		case <-tick.C:
			now := statsMessage{"stats", o.stats.Up.Load(), o.stats.Down.Load(), o.stats.TCP.Load(), o.stats.UDP.Load()}
			if now == last || !o.withStats.Load() {
				continue
			}
			last = now
			next = now
		case <-ctx.Done():
			return
		}
		if o.conn.Write(next) != nil {
			return
		}
	}
}

// listening must not be called concurrently.
func (o *outbox) listening(port uint16) {
	select {
	case <-o.ports: // an older one that has not been sent yet
	default:
	}
	o.ports <- listeningMessage{"listening", port}
}

// state must not be called concurrently.
func (o *outbox) state(s link.Status) {
	msg := stateMessage{T: "state", State: s.State, UDP: s.UDP, Msg: s.Msg}
	if s.Addr.IsValid() {
		msg.Addr = s.Addr.String()
	}
	if s.UDP == socks.UDPUnknown {
		msg.UDP = socks.UDPNone
	}
	if s.RTT > 0 {
		msg.RTT = max(1, s.RTT.Milliseconds())
	}
	for {
		select {
		case o.states <- msg:
			return
		default:
		}
		select {
		case <-o.states: // makes room; the newest state is what counts
		default:
		}
	}
}

func (o *outbox) log(level, format string, args ...any) {
	if !o.mayLog() {
		return
	}
	select {
	case o.logs <- logMessage{"log", level, fmt.Sprintf(format, args...)}:
	default:
	}
}

func (o *outbox) mayLog() bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	if now := time.Now(); now.Sub(o.windowStart) >= logWindow {
		o.windowStart = now
		o.logged = 0
	}
	o.logged++
	return o.logged <= maxLogs
}
