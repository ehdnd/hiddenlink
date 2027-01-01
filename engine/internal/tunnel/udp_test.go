package tunnel

import (
	"bytes"
	"context"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

func (b *bed) listenUDP() *gonet.UDPConn {
	b.Helper()
	socket, err := b.tablet.ListenUDP()
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { socket.Close() })
	return socket
}

func (b *bed) dialUDP(to netip.AddrPort) *gonet.UDPConn {
	b.Helper()
	socket, err := b.tablet.DialUDP(to)
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { socket.Close() })
	return socket
}

// expectReply sends a datagram and checks that it comes back from there.
func (b *bed) expectReply(socket *gonet.UDPConn, to, payload string) {
	b.Helper()
	target := netip.MustParseAddrPort(to)
	if _, err := socket.WriteTo([]byte(payload), net.UDPAddrFromAddrPort(target)); err != nil {
		b.Fatal(err)
	}
	socket.SetReadDeadline(time.Now().Add(5 * time.Second))
	got := make([]byte, 64<<10)
	n, from, err := socket.ReadFrom(got)
	if err != nil {
		b.Fatalf("no reply from %v: %v", to, err)
	}
	if from.String() != to || string(got[:n]) != payload {
		b.Fatalf("got %d bytes from %v, want %d from %v", n, from, len(payload), to)
	}
}

func TestUDP(t *testing.T) {
	for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPAssociate} {
		t.Run(string(mode), func(t *testing.T) {
			b := newBed(t, mode)
			one, two := b.listenUDP(), b.listenUDP()
			for range 3 {
				b.expectReply(one, "192.0.2.1:443", "first")
				b.expectReply(one, "198.51.100.77:9999", "second")
				b.expectReply(two, "192.0.2.1:443", "third")
			}
			if n := b.phone.Streams.Load(); n != 2 {
				t.Errorf("%d streams for 2 sockets", n)
			}
			if n := b.stats.UDP.Load(); n != 2 {
				t.Errorf("counted %d sessions, want 2", n)
			}
			// A reply can be faster than the counter of what it answers.
			eventually(t, "48 bytes are counted each way", func() bool {
				return b.stats.Up.Load() == 48 && b.stats.Down.Load() == 48
			})
		})
	}
}

func TestLargeDatagrams(t *testing.T) {
	for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPAssociate} {
		b := newBed(t, mode)
		for _, mtu := range []uint32{1500, 8500} {
			b.start(mtu)
			socket := b.listenUDP()
			// The network stack drops fragments with less than 4 bytes, so 1473 to 1475
			// bytes do not get through with the MTU 1500.
			for _, size := range []int{0, 1, 1472, 1476, 9000, 60000} {
				b.expectReply(socket, "192.0.2.1:443", strings.Repeat("x", size))
			}
		}
	}
}

func TestNoUDP(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	for _, to := range []string{"192.0.2.1:443", "172.19.0.2:54"} {
		socket := b.dialUDP(netip.MustParseAddrPort(to))
		eventually(t, to+" is unreachable", func() bool {
			_, err := socket.Write([]byte("x")) // reports what became of the one before
			return err != nil && strings.Contains(err.Error(), "refused")
		})
	}
}

// While the link is down or UDP is not explored yet, datagrams just get lost.
func TestUDPNotReady(t *testing.T) {
	b := newBed(t, socks.UDPUnknown)
	socket := b.dialUDP(netip.MustParseAddrPort("192.0.2.1:443"))
	for _, prepare := range []func(){func() {}, func() { b.link.set(nil) }} {
		prepare()
		socket.Write([]byte("x"))
		socket.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
		if _, err := socket.Read(make([]byte, 10)); err == nil || !strings.Contains(err.Error(), "timeout") {
			t.Errorf("got %v, want silence", err)
		}
	}
	b.setUDP(socks.UDPOverTCP)
	b.expectReply(b.listenUDP(), "192.0.2.1:443", "x")
}

func TestUnroutableDatagrams(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	socket := b.listenUDP()
	for _, to := range []string{"224.0.0.251:5353", "255.255.255.255:67", "169.254.1.1:1", "240.0.0.1:1"} {
		socket.WriteTo([]byte("x"), net.UDPAddrFromAddrPort(netip.MustParseAddrPort(to)))
	}
	b.expectReply(socket, "192.0.2.1:443", "y")
	if up := b.stats.Up.Load(); up != 1 {
		t.Errorf("sent %d bytes, want 1", up)
	}
}

func TestSessionsEnd(t *testing.T) {
	defer func(idle, probe time.Duration) { idleTimeout, probeTimeout = idle, probe }(idleTimeout, probeTimeout)
	idleTimeout, probeTimeout = 600*time.Millisecond, 200*time.Millisecond
	b := newBed(t, socks.UDPOverTCP)

	started := time.Now()
	b.expectReply(b.listenUDP(), "192.0.2.1:443", "x")
	eventually(t, "the idle session ends", func() bool { return b.stats.UDP.Load() == 0 && b.phone.Open.Load() == 0 })
	if d := time.Since(started); d < idleTimeout {
		t.Errorf("a session with replies ended after %v", d)
	}

	b.phone.SetListenPacket(fakephone.ListenNothing)
	started = time.Now()
	socket := b.dialUDP(netip.MustParseAddrPort("192.0.2.1:443"))
	socket.Write([]byte("x"))
	eventually(t, "a session exists", func() bool { return b.stats.UDP.Load() == 1 })
	eventually(t, "it ends without a reply", func() bool { return b.stats.UDP.Load() == 0 })
	if d := time.Since(started); d < probeTimeout || d > idleTimeout {
		t.Errorf("a session with one datagram and no reply ended after %v", d)
	}

	started = time.Now()
	socket.Write([]byte("x"))
	socket.Write([]byte("x"))
	eventually(t, "a session exists", func() bool { return b.stats.UDP.Load() == 1 })
	eventually(t, "it ends without a reply", func() bool { return b.stats.UDP.Load() == 0 })
	if d := time.Since(started); d < idleTimeout {
		t.Errorf("a session with two datagrams ended after %v", d)
	}
}

func TestSessionLimit(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	sockets := make([]*gonet.UDPConn, maxSessions+1)
	for i := range maxSessions {
		sockets[i] = b.listenUDP()
		b.expectReply(sockets[i], "192.0.2.1:443", "x")
	}
	b.expectReply(sockets[0], "192.0.2.1:443", "still in use")
	streams := b.phone.Streams.Load()
	sockets[maxSessions] = b.listenUDP()
	b.expectReply(sockets[maxSessions], "192.0.2.1:443", "one more")
	eventually(t, "a session makes room", func() bool { return b.stats.UDP.Load() == maxSessions })
	b.expectReply(sockets[0], "192.0.2.1:443", "x")
	b.expectReply(sockets[2], "192.0.2.1:443", "x")
	if n := b.phone.Streams.Load() - streams; n != 1 {
		t.Errorf("%d new streams, want only the one for the new socket", n)
	}
	b.expectReply(sockets[1], "192.0.2.1:443", "x") // the one that had to go
	if n := b.phone.Streams.Load() - streams; n != 2 {
		t.Errorf("%d new streams, want 2", n)
	}
}

func TestSessionWhoseProxyConnectionBreaks(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	opened := make(chan net.PacketConn, 2)
	b.phone.SetListenPacket(func() (net.PacketConn, error) {
		conn, err := fakephone.ListenInternet()
		opened <- conn
		return conn, err
	})
	socket := b.listenUDP()
	b.expectReply(socket, "192.0.2.1:443", "x")
	(<-opened).Close()
	eventually(t, "the session ends", func() bool { return b.stats.UDP.Load() == 0 })
	b.expectReply(socket, "192.0.2.1:443", "x")
}

// talk sends a datagram every 20 ms, like a call, until the test ends. The
// result tells whether one that was sent after a certain time has been answered.
func (b *bed) talk(to string) (answered func(since time.Time) bool) {
	b.Helper()
	socket := b.listenUDP()
	target := net.UDPAddrFromAddrPort(netip.MustParseAddrPort(to))
	began := time.Now()
	var latest atomic.Int64 // when the last one that was answered was sent
	go func() {
		for b.Context().Err() == nil {
			socket.WriteTo([]byte(time.Since(began).String()), target)
			time.Sleep(20 * time.Millisecond)
		}
	}()
	go func() {
		for buf := make([]byte, 100); ; {
			n, _, err := socket.ReadFrom(buf)
			if err != nil {
				return
			}
			sent, _ := time.ParseDuration(string(buf[:n]))
			latest.Store(int64(sent))
		}
	}()
	answered = func(since time.Time) bool { return began.Add(time.Duration(latest.Load())).After(since) }
	eventually(b, "the other side answers", func() bool { return answered(began) })
	return answered
}

// pause is how long the system waits for the phone on the only UDP connection.
func (b *bed) pause() time.Duration {
	b.tunnel.mu.Lock()
	defer b.tunnel.mu.Unlock()
	for _, s := range b.tunnel.sessions {
		if s.conn != nil {
			return s.conn.Pause()
		}
	}
	return 0
}

// setLongPause comes before newBed, so that the tunnel has ended when the old
// value returns.
func setLongPause(t *testing.T, pause time.Duration) {
	old := longPause
	t.Cleanup(func() { longPause = old })
	longPause = pause
}

// A call must not wait for about as long again as the phone was away.
func TestCallGoesOn(t *testing.T) {
	setLongPause(t, 300*time.Millisecond)
	b := newBed(t, socks.UDPOverTCP)
	answered := b.talk("192.0.2.1:443")
	b.turnRadio(false)
	b.link.set(nil)
	eventually(t, "the system waits for longer and longer", func() bool { return b.pause() > 1400*time.Millisecond })
	b.turnRadio(true)
	b.setUDP(socks.UDPOverTCP)
	back := time.Now()
	eventually(t, "the call is answered again", func() bool { return answered(back) })
	if d := time.Since(back); d > time.Second {
		t.Errorf("the call went on after %v", d)
	}
	if n := b.phone.Streams.Load(); n != 2 {
		t.Errorf("%d streams, want another one", n)
	}
	eventually(t, "the first one ends", func() bool { return b.stats.UDP.Load() == 1 })
}

// A game may not survive a new address, so the old connection is better if it
// goes on soon enough.
func TestShortBreakKeepsTheAddress(t *testing.T) {
	setLongPause(t, 300*time.Millisecond)
	b := newBed(t, socks.UDPOverTCP)
	answered := b.talk("192.0.2.1:443")
	session := func() (s *session) {
		b.tunnel.mu.Lock()
		defer b.tunnel.mu.Unlock()
		for _, s = range b.tunnel.sessions {
		}
		return s
	}
	first := session()
	b.turnRadio(false)
	eventually(t, "another connection is tried", func() bool {
		b.tunnel.mu.Lock()
		defer b.tunnel.mu.Unlock()
		return first.renewing
	})
	b.turnRadio(true)
	back := time.Now()
	eventually(t, "the attempt is over", func() bool {
		b.tunnel.mu.Lock()
		defer b.tunnel.mu.Unlock()
		return !first.renewing
	})
	eventually(t, "the game is answered again", func() bool { return answered(back) })
	if session() != first {
		t.Error("the old connection went on, but was given up")
	}
}

// A burst must not pile up when the proxy does not take it.
func TestStuckSession(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close() // never accepts anything
	stuck := &socks.Server{Addr: l.Addr().(*net.TCPAddr).AddrPort(), Dialer: &net.Dialer{}}
	b.link.set(&link.Path{Server: stuck, UDP: socks.UDPOverTCP, Resolvers: []netip.AddrPort{resolver1}, Life: t.Context()})
	socket := b.dialUDP(netip.MustParseAddrPort("192.0.2.1:443"))
	for range 10 * maxQueue {
		socket.Write(make([]byte, 1000))
	}
	eventually(t, "the queue is full", func() bool { return b.tunnel.queued.Load() == maxQueue*1000 })
	b.setUDP(socks.UDPOverTCP)
	eventually(t, "the session gives up", func() bool { return b.stats.UDP.Load() == 0 })
	if n := b.tunnel.queued.Load(); n != 0 {
		t.Errorf("%d bytes are still accounted for", n)
	}
}

func (b *bed) ask(query []byte) (answer []byte, took time.Duration) {
	b.Helper()
	socket := b.dialUDP(dnsServer)
	start := time.Now()
	socket.Write(query)
	socket.SetReadDeadline(time.Now().Add(6 * time.Second))
	answer = make([]byte, 64<<10)
	n, err := socket.Read(answer)
	if err != nil {
		b.Fatalf("no answer: %v", err)
	}
	return answer[:n], time.Since(start)
}

func TestDNS(t *testing.T) {
	for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPAssociate, socks.UDPNone, socks.UDPUnknown} {
		b := newBed(t, mode)
		for _, name := range []string{"one.example", "two.example"} {
			query := dns.Query(name)
			if answer, _ := b.ask(query); !bytes.Equal(answer, fakephone.Answer(query)) {
				t.Errorf("%q: got %q", mode, answer)
			}
		}
		want := int64(1)
		if mode == socks.UDPNone || mode == socks.UDPUnknown {
			want = 0
		}
		if n := b.phone.Streams.Load(); n != want {
			t.Errorf("%q: %d streams, want %d", mode, n, want)
		}
		if n := b.link.doubts.Load(); n != 0 {
			t.Errorf("%q: complained about UDP", mode)
		}
	}
}

// After a break the first query must not wait for the old connection.
func TestDNSGoesOn(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	query := dns.Query("example.com")
	b.ask(query)
	b.turnRadio(false)
	lost := b.dialUDP(dnsServer)
	lost.Write(query)
	mux := func() *mux {
		b.tunnel.resolver.mu.Lock()
		defer b.tunnel.resolver.mu.Unlock()
		return b.tunnel.resolver.mux
	}
	first := mux()
	eventually(t, "the system waits for too long", first.isStuck)
	b.turnRadio(true)
	if answer, took := b.ask(query); !dns.IsUseful(answer) || took > udpTimeout/2 {
		t.Errorf("%d bytes after %v", len(answer), took)
	}
	if mux() == first {
		t.Error("the old connection is still in use")
	}
}

func TestDNSInParallel(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	socket := b.dialUDP(dnsServer)
	query := dns.Query("example.org")
	const count = 200 // the same ID every time, as from different apps
	go func() {
		for range count {
			socket.Write(query)
			time.Sleep(time.Millisecond)
		}
	}()
	answer := make([]byte, 1000)
	socket.SetReadDeadline(time.Now().Add(5 * time.Second))
	for i := range count {
		n, err := socket.Read(answer)
		if err != nil || !bytes.Equal(answer[:n], fakephone.Answer(query)) {
			t.Fatalf("answer %d: %q, %v", i, answer[:n], err)
		}
	}
	if n := b.phone.Requests.Load(); n != 1 {
		t.Errorf("%d requests to the phone, want one for all queries", n)
	}
}

// Without answers over UDP, both servers get their time and TCP helps out.
func TestDNSFallsBackToTCP(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	b.phone.SetListenPacket(fakephone.ListenNothing)
	query := dns.Query("example.org")
	answer, took := b.ask(query)
	if !bytes.Equal(answer, fakephone.Answer(query)) {
		t.Errorf("got %q", answer)
	}
	if took < 2*udpTimeout || took > 2*udpTimeout+time.Second {
		t.Errorf("took %v", took)
	}
	if n := b.link.doubts.Load(); n != 1 {
		t.Errorf("%d complaints about UDP, want 1", n)
	}
	b.phone.SetListenPacket(fakephone.ListenInternet) // helps only if the old socket is given up
	if _, took := b.ask(query); took > udpTimeout {
		t.Errorf("the next query took %v", took)
	}
}

// lossyInternet swallows the datagrams to one address, like a carrier that blocks a DNS server.
type lossyInternet struct {
	net.PacketConn
	blocked netip.Addr
}

func (c lossyInternet) WriteTo(b []byte, to net.Addr) (int, error) {
	if to.(*net.UDPAddr).AddrPort().Addr().Unmap() == c.blocked {
		return len(b), nil
	}
	return c.PacketConn.WriteTo(b, to)
}

// Only the first queries wait for a DNS server that never answers.
func TestDNSServerIsBlocked(t *testing.T) {
	for _, mode := range []socks.UDPMode{socks.UDPOverTCP, socks.UDPNone} {
		b := newBed(t, mode)
		b.phone.SetListenPacket(func() (net.PacketConn, error) {
			conn, err := fakephone.ListenInternet()
			return lossyInternet{conn, resolver1.Addr()}, err
		})
		b.mu.Lock()
		b.silent = resolver1
		b.mu.Unlock()
		for i := range 4 {
			query := dns.Query("example.org")
			answer, took := b.ask(query)
			if !bytes.Equal(answer, fakephone.Answer(query)) {
				t.Errorf("%q: got %q", mode, answer)
			}
			if i >= tolerated && took > 300*time.Millisecond {
				t.Errorf("%q: query %d took %v", mode, i+1, took)
			}
		}
	}
}

func TestDetour(t *testing.T) {
	other := netip.MustParseAddrPort("9.9.9.9:53")
	list := []netip.AddrPort{resolver1, resolver2}
	query := dns.Query("example.org")
	good, bad := fakephone.Answer(query), dns.ServFail(query)
	// ask lets one of the servers answer the next query, and says who was asked first.
	ask := func(d *detour, servers []netip.AddrPort, from netip.AddrPort, answer []byte) netip.AddrPort {
		asked := d.order(servers)
		d.learn(asked, from, answer)
		return asked[0]
	}
	onDetour := func(t *testing.T) *detour {
		d := &detour{}
		for range tolerated {
			if first := ask(d, list, resolver2, good); first != resolver1 {
				t.Fatalf("asked %v too early", first)
			}
		}
		if first := ask(d, list, resolver2, good); first != resolver2 {
			t.Fatalf("still asks %v", first)
		}
		return d
	}

	t.Run("single losses", func(t *testing.T) {
		d := &detour{}
		for range 10 {
			for _, from := range []netip.AddrPort{resolver2, resolver1} {
				if first := ask(d, list, from, good); first != resolver1 {
					t.Fatalf("asked %v", first)
				}
			}
		}
	})
	t.Run("a server that refuses", func(t *testing.T) {
		d := &detour{}
		for range 10 {
			if first := ask(d, list, resolver2, bad); first != resolver1 {
				t.Fatalf("asked %v", first)
			}
		}
	})
	t.Run("the detour fails", func(t *testing.T) {
		for _, end := range []struct {
			from   netip.AddrPort
			answer []byte
		}{{resolver1, good}, {resolver2, bad}} {
			d := onDetour(t)
			ask(d, list, end.from, end.answer)
			if first := d.order(list)[0]; first != resolver1 {
				t.Errorf("asks %v", first)
			}
		}
	})
	t.Run("another list", func(t *testing.T) {
		d := onDetour(t)
		old := d.order(list)
		changed := []netip.AddrPort{other, resolver2}
		if first := d.order(changed)[0]; first != other {
			t.Errorf("asks %v", first)
		}
		for range tolerated {
			d.learn(old, resolver2, good) // answers to queries from before
		}
		if first := d.order(changed)[0]; first != other {
			t.Errorf("asks %v after late answers", first)
		}
	})
	t.Run("another chance", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			d := onDetour(t)
			time.Sleep(detourLength)
			for _, want := range []netip.AddrPort{resolver1, resolver2} { // one miss is enough now
				if first := ask(d, list, resolver2, good); first != want {
					t.Errorf("asked %v, want %v", first, want)
				}
			}
			time.Sleep(detourLength)
			ask(d, list, resolver1, good)
			ask(d, list, resolver2, good)
			if first := d.order(list)[0]; first != resolver1 {
				t.Errorf("asks %v although the first one answers again", first)
			}
		})
	})
}

func TestDNSWithoutUoT(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	b.phone.SetUoT(false) // the phone changed its mind after the link was explored
	query := dns.Query("example.org")
	answer, took := b.ask(query)
	if !bytes.Equal(answer, fakephone.Answer(query)) || took > time.Second {
		t.Errorf("got %q after %v", answer, took)
	}
}

func TestDNSFails(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	b.phone.SetListenPacket(fakephone.ListenNothing)
	b.phone.SetOffline(true)
	query := dns.Query("example.org")
	want := dns.ServFail(query)
	if answer, took := b.ask(query); !bytes.Equal(answer, want) || took > queryTimeout+time.Second {
		t.Errorf("offline: got %q after %v", answer, took)
	}
	b.link.set(nil)
	if answer, took := b.ask(query); !bytes.Equal(answer, want) || took > queryTimeout+time.Second {
		t.Errorf("no link: got %q after %v", answer, took)
	}
}

// Answers that are too large for UDP make the app ask again over TCP.
func TestDNSTruncation(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	large := func(query []byte) []byte { return append(fakephone.Answer(query), make([]byte, 2000)...) }
	b.serve(53, func(c *net.TCPConn) {
		for {
			query, err := dns.ReadMessage(c)
			if err != nil {
				return
			}
			dns.WriteMessage(c, large(query))
		}
	})
	query := dns.Query("example.org")
	if answer, _ := b.ask(query); !bytes.Equal(answer, dns.Fit(large(query), query)) || len(answer) > 512 {
		t.Errorf("got %d bytes", len(answer))
	}
	conn, err := b.tablet.DialTCP(t.Context(), dnsServer)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	dns.WriteMessage(conn, query)
	if answer, err := dns.ReadMessage(conn); err != nil || !bytes.Equal(answer, large(query)) {
		t.Errorf("over TCP: got %d bytes, %v", len(answer), err)
	}
}

// A stream that takes no more data must not hold up the queries behind it.
func TestDNSStuckStream(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	m := &mux{path: b.link.Current(), opened: make(chan struct{}), pending: map[uint16]pendingQuery{}}
	m.ctx, m.close = context.WithCancel(t.Context())
	m.conn = stuckConn{m.ctx}
	close(m.opened)
	start := time.Now()
	var wg sync.WaitGroup
	for range 10 {
		wg.Go(func() {
			if _, _, err := m.ask(t.Context(), dns.Query("example.org"), m.path.Resolvers); err == nil {
				t.Error("got an answer")
			}
		})
	}
	wg.Wait()
	if d := time.Since(start); d > udpTimeout+time.Second {
		t.Errorf("stuck for %v", d)
	}
}

// stuckConn blocks until it is closed, like a connection with full buffers.
type stuckConn struct{ closed context.Context }

func (c stuckConn) Send([]byte, netip.AddrPort) error { <-c.closed.Done(); return net.ErrClosed }
func (c stuckConn) Receive() ([]byte, netip.AddrPort, error) {
	<-c.closed.Done()
	return nil, netip.AddrPort{}, net.ErrClosed
}
func (c stuckConn) Pause() time.Duration { return 0 }
func (c stuckConn) Close() error         { return nil }
