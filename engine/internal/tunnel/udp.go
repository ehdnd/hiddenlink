package tunnel

import (
	"context"
	"net/netip"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"

	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

const (
	maxSessions = 512
	maxQueue    = 64       // datagrams of one session on their way to the proxy
	maxQueued   = 16 << 20 // bytes of all sessions together

	lookInterval = 200 * time.Millisecond // between looks at the connection of a session
	renewalTime  = 2 * time.Second        // to open another one, with two attempts of the system
)

// Variables for the sake of the tests.
var (
	idleTimeout  = 60 * time.Second
	probeTimeout = 20 * time.Second // after a single datagram without any reply

	// A call does not wait longer than this for the connection to the phone, if it
	// can have another one. That changes its address on the internet, which some
	// games do not survive, so they are better off with a shorter pause.
	longPause = 2 * time.Second
)

type datagram struct {
	payload []byte
	to      netip.AddrPort
}

// session carries the datagrams of one UDP socket of an app.
type session struct {
	app     netip.AddrPort
	queue   chan datagram
	close   context.CancelFunc
	created time.Time
	used    atomic.Int64 // nanoseconds from created to the last datagram, in either direction
	replied atomic.Bool

	// The rest needs Tunnel.mu.
	conn     socks.PacketConn // nil until it is open
	looked   time.Time        // at conn
	renewing bool             // another session is about to take over
}

func (s *session) touch()              { s.used.Store(int64(time.Since(s.created))) }
func (s *session) lastUsed() time.Time { return s.created.Add(time.Duration(s.used.Load())) }

// handleUDP takes a datagram from an app. It must not block. The result false
// makes the stack answer with "port unreachable".
func (t *Tunnel) handleUDP(id stack.TransportEndpointID, pkt *stack.PacketBuffer) bool {
	app := addrPort(id.RemoteAddress, id.RemotePort)
	target := addrPort(id.LocalAddress, id.LocalPort)
	if target.Addr() == t.DNS() {
		if target.Port() != dnsPort {
			return false
		}
		t.handleQuery(app, target, pkt.Data().AsRange().ToSlice())
		return true
	}
	if !routable(target.Addr()) {
		return true
	}

	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return true
	}
	s := t.sessions[app]
	if s == nil {
		path := t.Link.Current()
		if path == nil || path.UDP == socks.UDPUnknown {
			return true // it may work in a moment, and the app will try again
		}
		if path.UDP == socks.UDPNone {
			return false
		}
		s = t.openSession(app, target, path)
	} else if s.isStuck() {
		t.renewSession(s, target)
	}
	size := int64(pkt.Data().Size())
	if t.queued.Load()+size > maxQueued {
		return true
	}
	select {
	case s.queue <- datagram{pkt.Data().AsRange().ToSlice(), target}:
		t.queued.Add(size)
	default: // the proxy is too slow; UDP may lose datagrams
	}
	return true
}

// openSession needs t.mu.
func (t *Tunnel) openSession(app, target netip.AddrPort, path *link.Path) *session {
	if len(t.sessions) >= maxSessions {
		t.evictSession()
	}
	return t.startSession(app, path.Life, func(ctx context.Context) (socks.PacketConn, error) {
		return path.Server.OpenPacketConn(ctx, path.UDP, target)
	})
}

// startSession needs t.mu.
func (t *Tunnel) startSession(app netip.AddrPort, life context.Context, open func(context.Context) (socks.PacketConn, error)) *session {
	ctx, cancel := context.WithCancel(t.ctx)
	s := &session{app: app, queue: make(chan datagram, maxQueue), close: cancel, created: time.Now()}
	t.sessions[app] = s
	t.Stats.UDP.Add(1)
	t.wg.Go(func() {
		defer t.endSession(s)
		stop := context.AfterFunc(life, cancel)
		defer stop()
		conn, err := open(ctx)
		if err != nil {
			return
		}
		t.mu.Lock()
		s.conn = conn
		t.mu.Unlock()
		t.runSession(ctx, s, conn)
	})
	return s
}

// isStuck looks now and then whether the connection makes the app wait. It
// needs Tunnel.mu.
func (s *session) isStuck() bool {
	if s.conn == nil || s.renewing || time.Since(s.looked) < lookInterval {
		return false
	}
	s.looked = time.Now()
	return s.conn.Pause() > longPause
}

// renewSession opens another connection for a socket whose session is stuck,
// because the phone was away and may be back. If the old one still waits then, a
// new session takes its place. It needs t.mu.
func (t *Tunnel) renewSession(old *session, target netip.AddrPort) {
	path := t.Link.Current()
	if path == nil || path.UDP != socks.UDPOverTCP {
		return
	}
	old.renewing = true
	t.wg.Go(func() {
		ctx, cancel := context.WithTimeout(t.ctx, renewalTime)
		defer cancel()
		conn, err := path.Server.OpenPacketConn(ctx, path.UDP, target)
		t.mu.Lock()
		defer t.mu.Unlock()
		old.renewing = false
		if err != nil {
			return
		}
		if t.closed || t.sessions[old.app] != old || old.conn.Pause() <= longPause {
			conn.Close()
			return
		}
		old.close()
		t.startSession(old.app, path.Life, func(context.Context) (socks.PacketConn, error) { return conn, nil })
	})
}

// evictSession ends the session that has been idle for the longest time. It
// needs t.mu.
func (t *Tunnel) evictSession() {
	var oldest *session
	for _, s := range t.sessions {
		if oldest == nil || s.lastUsed().Before(oldest.lastUsed()) {
			oldest = s
		}
	}
	oldest.close()
	delete(t.sessions, oldest.app)
}

func (t *Tunnel) endSession(s *session) {
	defer t.Stats.UDP.Add(-1) // once nothing of it is left
	s.close()
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.sessions[s.app] == s {
		delete(t.sessions, s.app)
	}
	for len(s.queue) > 0 {
		t.queued.Add(-int64(len((<-s.queue).payload)))
	}
}

func (t *Tunnel) runSession(ctx context.Context, s *session, conn socks.PacketConn) {
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	t.wg.Go(func() {
		defer s.close()
		t.receiveUDP(s, conn)
	})

	sent := 0
	idle := time.NewTimer(probeTimeout)
	defer idle.Stop()
	for {
		select {
		case d := <-s.queue:
			t.queued.Add(-int64(len(d.payload)))
			if conn.Send(d.payload, d.to) != nil {
				return
			}
			t.Stats.Up.Add(uint64(len(d.payload)))
			s.touch()
			sent++
		case <-idle.C:
			limit := idleTimeout
			if sent <= 1 && !s.replied.Load() {
				limit = probeTimeout
			}
			left := time.Until(s.lastUsed().Add(limit))
			if left <= 0 {
				return
			}
			idle.Reset(left)
		case <-ctx.Done():
			return
		}
	}
}

func (t *Tunnel) receiveUDP(s *session, conn socks.PacketConn) {
	for {
		payload, from, err := conn.Receive()
		if err != nil {
			return
		}
		t.Stats.Down.Add(uint64(len(payload)))
		s.touch()
		s.replied.Store(true)
		if from.Addr().Is4() {
			t.writeUDP(from, s.app, payload)
		}
	}
}

// writeUDP sends a datagram to an app. Like any datagram, it may get lost.
func (t *Tunnel) writeUDP(from, app netip.AddrPort, payload []byte) {
	route, err := t.stack.FindRoute(nic, tcpip.AddrFrom4(from.Addr().As4()), tcpip.AddrFrom4(app.Addr().As4()), header.IPv4ProtocolNumber, false)
	if err != nil {
		return
	}
	defer route.Release()
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
		ReserveHeaderBytes: int(route.MaxHeaderLength()) + header.UDPMinimumSize,
		Payload:            buffer.MakeWithData(payload),
	})
	defer pkt.DecRef()
	udp := header.UDP(pkt.TransportHeader().Push(header.UDPMinimumSize))
	pkt.TransportProtocolNumber = header.UDPProtocolNumber
	length := uint16(header.UDPMinimumSize + len(payload))
	udp.Encode(&header.UDPFields{SrcPort: from.Port(), DstPort: app.Port(), Length: length})
	sum := route.PseudoHeaderChecksum(header.UDPProtocolNumber, length)
	sum = checksum.Combine(sum, pkt.Data().Checksum())
	udp.SetChecksum(^udp.CalculateChecksum(sum))
	route.WritePacket(stack.NetworkHeaderParams{Protocol: header.UDPProtocolNumber, TTL: route.DefaultTTL()}, pkt)
}
