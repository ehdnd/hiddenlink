package tunnel

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/netip"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/loopback"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/faketablet"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

var (
	dnsServer = netip.MustParseAddrPort("172.19.0.2:53")
	resolver1 = netip.MustParseAddrPort("1.1.1.1:53")
	resolver2 = netip.MustParseAddrPort("8.8.8.8:53")
	website   = netip.MustParseAddr("192.0.2.1")
)

// The website offers a different service on each port.
const (
	portEcho    = 7
	portCount   = 8  // says how many bytes it got, once the client is done
	portGreet   = 9  // says hello, ends, and records what comes after that
	portReset   = 10 // resets the connection after the first byte
	portSource  = 11 // sends as many random bytes as the client asks for
	portSwallow = 12
	portHold    = 13 // for tests with a service of their own
)

// bed is a tablet, a tunnel and a phone with a small internet behind it.
type bed struct {
	*testing.T
	tablet *faketablet.Tablet
	tunnel *Tunnel
	radio  *radio
	phone  *fakephone.Phone
	server *socks.Server
	link   *fixedLink
	stats  *Stats

	greeted chan string // what clients of portGreet said after the greeting
	resets  chan error  // how connections to portSwallow ended

	mu       sync.Mutex
	services map[uint16]func(*net.TCPConn)
	silent   netip.AddrPort // takes TCP connections but never answers
}

// radio is the Wi-Fi between the tablet and the phone. While it is off, the
// system on the side of the phone throws away whatever arrives.
type radio struct {
	*net.TCPListener
	mu    sync.Mutex
	conns []*net.TCPConn
}

func (r *radio) Accept() (net.Conn, error) {
	conn, err := r.AcceptTCP()
	if err != nil {
		return nil, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.conns = append(r.conns, conn)
	return conn, nil
}

func (b *bed) turnRadio(on bool) {
	b.Helper()
	b.radio.mu.Lock()
	defer b.radio.mu.Unlock()
	sockets := []syscall.Conn{b.radio.TCPListener}
	for _, conn := range b.radio.conns {
		sockets = append(sockets, conn)
	}
	nothing := unix.SockFilter{Code: unix.BPF_RET | unix.BPF_K}
	for _, socket := range sockets {
		raw, err := socket.SyscallConn()
		if err != nil {
			b.Fatal(err)
		}
		gone := raw.Control(func(fd uintptr) {
			if on {
				err = unix.SetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_DETACH_FILTER, 0)
			} else {
				err = unix.SetsockoptSockFprog(int(fd), unix.SOL_SOCKET, unix.SO_ATTACH_FILTER, &unix.SockFprog{Len: 1, Filter: &nothing})
			}
		})
		if gone == nil && err != nil {
			b.Fatal(err)
		}
	}
}

// fixedLink is a Link that tests switch by hand.
type fixedLink struct {
	mu      sync.Mutex
	path    *link.Path
	changed chan struct{}
	doubts  atomic.Int64
}

func (l *fixedLink) set(p *link.Path) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.path = p
	close(l.changed)
	l.changed = make(chan struct{})
}

func (l *fixedLink) Current() *link.Path {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.path
}

func (l *fixedLink) Wait(ctx context.Context) (*link.Path, error) {
	for {
		l.mu.Lock()
		path, changed := l.path, l.changed
		l.mu.Unlock()
		if path != nil {
			return path, nil
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

func (l *fixedLink) DoubtUDP() { l.doubts.Add(1) }

func newBed(t *testing.T, mode socks.UDPMode) *bed {
	t.Helper()
	b := &bed{
		T:       t,
		link:    &fixedLink{changed: make(chan struct{})},
		stats:   &Stats{},
		greeted: make(chan string, 1),
		resets:  make(chan error, 100),
	}
	b.services = map[uint16]func(*net.TCPConn){
		portEcho: func(c *net.TCPConn) { io.Copy(c, c) },
		portCount: func(c *net.TCPConn) {
			n, _ := io.Copy(io.Discard, c)
			fmt.Fprintf(c, "%d bytes", n)
		},
		portGreet: func(c *net.TCPConn) {
			io.WriteString(c, "hello")
			c.CloseWrite()
			rest, _ := io.ReadAll(c)
			b.greeted <- string(rest)
		},
		portReset: func(c *net.TCPConn) {
			c.Read(make([]byte, 1))
			c.SetLinger(0)
		},
		portSource: func(c *net.TCPConn) {
			var size [8]byte
			io.ReadFull(c, size[:])
			io.CopyN(c, random(), int64(binary.BigEndian.Uint64(size[:])))
		},
		portSwallow: func(c *net.TCPConn) {
			_, err := io.Copy(io.Discard, c)
			b.resets <- err
		},
		53: func(c *net.TCPConn) { fakephone.ServeDNS(c) },
	}
	b.phone = &fakephone.Phone{
		Dial:      b.dialInternet,
		Associate: true,
	}
	b.phone.SetCode("123456")
	b.phone.SetListenPacket(fakephone.ListenInternet)
	var listen net.ListenConfig
	listen.SetMultipathTCP(false) // or else turnRadio does not work
	l, err := listen.Listen(t.Context(), "tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	b.radio = &radio{TCPListener: l.(*net.TCPListener)}
	go b.phone.Serve(b.radio)

	b.server = &socks.Server{
		Addr: l.Addr().(*net.TCPAddr).AddrPort(), User: "tab", Pass: "123456", Dialer: &net.Dialer{},
	}
	b.setUDP(mode)
	b.start(8500)
	return b
}

func (b *bed) setUDP(mode socks.UDPMode) {
	b.link.set(&link.Path{
		Server: b.server, UDP: mode, Resolvers: []netip.AddrPort{resolver1, resolver2}, Life: b.Context(),
	})
}

// start connects a tablet with the given MTU, instead of the one before.
func (b *bed) start(mtu uint32) {
	b.Helper()
	if b.tunnel != nil {
		b.tunnel.Close()
		b.tablet.Close()
	}
	tablet, tun, err := faketablet.New(mtu)
	if err != nil {
		b.Fatal(err)
	}
	tunnel, err := Start(Config{
		FD: tun, MTU: mtu, Link: b.link, Stats: b.stats,
		DNS:    dnsServer.Addr,
		Broken: func(err error) { b.Errorf("the tun device broke: %v", err) },
	})
	if err != nil {
		b.Fatal(err)
	}
	b.tablet, b.tunnel = tablet, tunnel
	b.Cleanup(func() {
		if b.tunnel == tunnel {
			tunnel.Close()
			tablet.Close()
		}
	})
}

func (b *bed) dial(port uint16) *gonet.TCPConn {
	b.Helper()
	conn, err := b.tryDial(port)
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { conn.Close() })
	return conn
}

func (b *bed) tryDial(port uint16) (*gonet.TCPConn, error) {
	ctx, cancel := context.WithTimeout(b.Context(), 20*time.Second)
	defer cancel()
	return b.tablet.DialTCP(ctx, netip.AddrPortFrom(website, port))
}

// serve replaces what the website offers on a port.
func (b *bed) serve(port uint16, f func(*net.TCPConn)) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.services[port] = f
}

// dialInternet connects the phone to one of the services, or to a resolver.
func (b *bed) dialInternet(target netip.AddrPort) (net.Conn, error) {
	b.mu.Lock()
	serve := b.services[target.Port()]
	if target == b.silent {
		serve = func(c *net.TCPConn) { io.Copy(io.Discard, c) }
	}
	b.mu.Unlock()
	if serve == nil {
		return nil, fakephone.Refusal(5)
	}
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	defer l.Close()
	near, err := net.Dial("tcp4", l.Addr().String())
	if err != nil {
		return nil, err
	}
	far, err := l.Accept()
	if err != nil {
		return nil, err
	}
	go func() {
		defer far.Close()
		serve(far.(*net.TCPConn))
	}()
	return near, nil
}

// random returns an endless stream that is the same every time.
func random() io.Reader { return rand.NewChaCha8([32]byte{}) }

func digest(t testing.TB, r io.Reader, size int64) [32]byte {
	t.Helper()
	h := sha256.New()
	if n, err := io.CopyN(h, r, size); err != nil {
		t.Fatalf("after %d of %d bytes: %v", n, size, err)
	}
	return [32]byte(h.Sum(nil))
}

func eventually(t testing.TB, what string, ok func() bool) {
	t.Helper()
	for range 500 {
		if ok() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	buf := make([]byte, 1<<20)
	t.Fatalf("%s: not within 5 s\n%s", what, buf[:runtime.Stack(buf, true)])
}

func TestTCPEcho(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portEcho)
	for range 3 {
		io.WriteString(conn, "ping")
		got := make([]byte, 4)
		if _, err := io.ReadFull(conn, got); err != nil || string(got) != "ping" {
			t.Fatalf("got %q, %v", got, err)
		}
	}
	if tcp := b.stats.TCP.Load(); tcp != 1 {
		t.Errorf("%d flows, want 1", tcp)
	}
	conn.Close()
	eventually(t, "the flow ends", func() bool { return b.stats.TCP.Load() == 0 && b.phone.Open.Load() == 0 })
	if up, down := b.stats.Up.Load(), b.stats.Down.Load(); up != 12 || down != 12 {
		t.Errorf("counted %d bytes up and %d down, want 12", up, down)
	}
}

func TestAppEndsFirst(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portCount)
	io.WriteString(conn, strings.Repeat("x", 100_000))
	conn.CloseWrite()
	if got, err := io.ReadAll(conn); err != nil || string(got) != "100000 bytes" {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestServerEndsFirst(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portGreet)
	if got, err := io.ReadAll(conn); err != nil || string(got) != "hello" {
		t.Fatalf("got %q, %v", got, err)
	}
	time.Sleep(50 * time.Millisecond)
	if _, err := io.WriteString(conn, "one more thing"); err != nil {
		t.Fatal(err)
	}
	conn.CloseWrite()
	if got := <-b.greeted; got != "one more thing" {
		t.Fatalf("the server got %q", got)
	}
	conn.Close()
	eventually(t, "the flow ends", func() bool { return b.stats.TCP.Load() == 0 && b.phone.Open.Load() == 0 })
}

func TestRefused(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	for name, target := range map[string]string{
		"port of the website":    "192.0.2.1:81",
		"DNS over TLS":           "172.19.0.2:853",
		"link-local":             "169.254.1.1:7",
		"address of no use":      "240.0.0.1:7",
		"address of the network": "0.1.2.3:7",
	} {
		start := time.Now()
		conn, err := b.tablet.DialTCP(t.Context(), netip.MustParseAddrPort(target))
		if err == nil {
			conn.Close()
			t.Errorf("%s: connected", name)
		} else if !strings.Contains(err.Error(), "refused") {
			t.Errorf("%s: %v", name, err)
		}
		if d := time.Since(start); d > time.Second {
			t.Errorf("%s: took %v", name, d)
		}
	}
	if n := b.phone.Requests.Load(); n != 1 {
		t.Errorf("%d requests to the phone, want only the one for the website", n)
	}
}

func TestRoutable(t *testing.T) {
	for addr, want := range map[string]bool{
		"1.1.1.1": true, "192.168.49.50": true, "239.255.255.255": false, "223.255.255.255": true,
		"0.0.0.0": false, "0.1.2.3": false, "127.0.0.1": false, "169.254.1.1": false,
		"224.0.0.251": false, "240.0.0.1": false, "255.255.255.255": false,
	} {
		if got := routable(netip.MustParseAddr(addr)); got != want {
			t.Errorf("%s: %v", addr, got)
		}
	}
}

func TestResetByServer(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portReset)
	io.WriteString(conn, "x")
	if _, err := io.ReadAll(conn); err == nil || !strings.Contains(err.Error(), "reset") {
		t.Fatalf("got %v, want a reset", err)
	}
	eventually(t, "the flow ends", func() bool { return b.stats.TCP.Load() == 0 && b.phone.Open.Load() == 0 })
}

func TestResetByApp(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portSwallow)
	io.WriteString(conn, "x")
	eventually(t, "the byte arrives", func() bool { return b.stats.Up.Load() == 1 })
	b.tablet.KillApps()
	if err := <-b.resets; !errors.Is(err, syscall.ECONNRESET) {
		t.Fatalf("the server saw %v, want a reset", err)
	}
	eventually(t, "the flow ends", func() bool { return b.stats.TCP.Load() == 0 && b.phone.Open.Load() == 0 })
}

// An app that has ended its side and reads the answer must not take a reset for
// the end of it. That was a race, hence the many connections.
func TestResetOfHalfClosed(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	b.serve(portHold, func(c *net.TCPConn) {
		io.Copy(io.Discard, c)
		io.WriteString(c, "a part of the answer")
		time.Sleep(2 * time.Millisecond)
		c.SetLinger(0)
		c.Close()
	})
	var wg sync.WaitGroup
	var wrong atomic.Int64
	for range 16 {
		wg.Go(func() {
			for range 250 {
				conn, err := b.tryDial(portHold)
				if err != nil {
					t.Error(err)
					return
				}
				conn.CloseWrite()
				if _, err := io.ReadAll(conn); err == nil {
					wrong.Add(1)
				}
				conn.Close()
			}
		})
	}
	wg.Wait()
	if n := wrong.Load(); n > 0 {
		t.Errorf("%d broken answers looked complete", n)
	}
}

// The network stack reports a reset only once. Whoever comes later must not take
// it for the end of the data.
func TestResetIsNotTheEnd(t *testing.T) {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	defer s.Destroy()
	apps := make(chan *appConn, 1)
	forwarder := tcp.NewForwarder(s, 0, 1, func(r *tcp.ForwarderRequest) { apps <- accept(r) })
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, forwarder.HandlePacket)
	addr := tcpip.AddrFrom4([4]byte{10, 0, 0, 1})
	s.CreateNIC(nic, loopback.New())
	s.AddProtocolAddress(nic, tcpip.ProtocolAddress{
		Protocol: ipv4.ProtocolNumber, AddressWithPrefix: addr.WithPrefix(),
	}, stack.AddressProperties{})
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: nic}})

	peer, err := gonet.DialTCP(s, tcpip.FullAddress{NIC: nic, Addr: addr, Port: 7}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	app := <-apps
	defer app.Close()
	peer.SetDeadline(time.Now().Add(5 * time.Second))
	app.Write([]byte("xx"))
	peer.Read(make([]byte, 1))
	peer.Close() // before it has read everything, which causes a reset
	eventually(t, "the reset arrives", func() bool { return app.state() == tcp.StateError })
	if _, err := app.Write([]byte("x")); err == nil {
		t.Error("wrote to a broken connection")
	}
	if _, err := app.Read(make([]byte, 1)); err == nil || err == io.EOF {
		t.Errorf("read %v, want an error", err)
	}
}

func TestProbe(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn := b.dial(portEcho)
	io.WriteString(conn, "x")
	io.ReadFull(conn, make([]byte, 1))
	expectIdle := func(want time.Duration) {
		t.Helper()
		b.tunnel.mu.Lock()
		defer b.tunnel.mu.Unlock()
		if len(b.tunnel.proxies) != 1 {
			t.Fatalf("%d connections to the phone, want 1", len(b.tunnel.proxies))
		}
		for proxy := range b.tunnel.proxies {
			raw, err := proxy.SyscallConn()
			if err != nil {
				t.Fatal(err)
			}
			raw.Control(func(fd uintptr) {
				got, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_KEEPIDLE)
				if err != nil || got != int(want/time.Second) {
					t.Errorf("asks after %d idle seconds (%v), want %v", got, err, want)
				}
			})
		}
	}
	b.tunnel.Probe()
	expectIdle(probeTime)
	time.Sleep(probeTime / 2)
	b.tunnel.Probe()
	time.Sleep(probeTime * 3 / 4)
	expectIdle(probeTime) // the end of the first check must not end the second one
	time.Sleep(probeTime * 3 / 10)
	expectIdle(ProxyKeepAlive.Idle) // otherwise every idle connection would keep the phone awake
}

// hasty asks as soon as it knows the idle time. Linux does that at the next tick
// of its clock, which hardly ever comes between two calls.
type hasty struct {
	knows, asked net.KeepAliveConfig
}

func (h *hasty) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	if config.Idle >= 0 && h.asked.Idle == 0 {
		h.asked = h.knows
		h.asked.Idle = config.Idle
	}
	h.knows = config
	return nil
}

func TestAskWithTheRightInterval(t *testing.T) {
	system := hasty{knows: ProxyKeepAlive}
	ask(&system)
	if system.asked != probing {
		t.Errorf("asks with %+v, want %+v", system.asked, probing)
	}
}

func TestManyConnections(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	const size = 200_000
	want := digest(t, random(), size)
	var wg sync.WaitGroup
	for range 200 {
		wg.Go(func() {
			conn, err := b.tryDial(portEcho)
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			go func() {
				io.CopyN(conn, random(), size)
				conn.CloseWrite()
			}()
			h := sha256.New()
			if n, err := io.Copy(h, conn); err != nil || n != size || [32]byte(h.Sum(nil)) != want {
				t.Errorf("%d of %d bytes came back, %v", n, size, err)
			}
		})
	}
	wg.Wait()
	eventually(t, "all flows end", func() bool { return b.stats.TCP.Load() == 0 && b.phone.Open.Load() == 0 })
}

func TestLargeDownload(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	const size = 100 << 20
	want := digest(t, random(), size)
	conn := b.dial(portSource)
	conn.Write(binary.BigEndian.AppendUint64(nil, size))
	start := time.Now()
	if got := digest(t, conn, size); got != want {
		t.Fatal("the data is damaged")
	}
	t.Logf("%.0f Mbit/s", size*8/1e6/time.Since(start).Seconds())
	if n, err := conn.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Errorf("after the end: %d bytes, %v", n, err)
	}
}

func TestLargeUpload(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	const size = 100 << 20
	want := digest(t, random(), size)
	conn := b.dial(portEcho)
	go func() {
		io.CopyN(conn, random(), size)
		conn.CloseWrite()
	}()
	start := time.Now()
	if got := digest(t, conn, size); got != want {
		t.Fatal("the data is damaged")
	}
	t.Logf("%.0f Mbit/s in both directions at once", size*8/1e6/time.Since(start).Seconds())
}

// An app that ends its side and disappears leaves a connection that nobody will
// ever end, unless the server does.
func TestOrphanedConnection(t *testing.T) {
	defer func(d time.Duration) { halfClosedAlive = d }(halfClosedAlive)
	halfClosedAlive = 600 * time.Millisecond // systems answer such probes at most every 500 ms
	b := newBed(t, socks.UDPNone)
	hold := make(chan struct{})
	defer close(hold)
	b.serve(portHold, func(c *net.TCPConn) {
		io.Copy(io.Discard, c)
		<-hold
	})
	conn := b.dial(portHold)
	io.WriteString(conn, "x")
	conn.CloseWrite()
	eventually(t, "the data arrives", func() bool { return b.stats.Up.Load() == 1 })
	time.Sleep(halfClosedAlive + 200*time.Millisecond)
	if b.stats.TCP.Load() != 1 {
		t.Fatal("the app is still there, but its connection is not")
	}
	conn.Close()
	eventually(t, "the flow ends", func() bool { return b.stats.TCP.Load() == 0 })
}

// An app that does not read must slow the server down instead of filling memory.
func TestSlowReader(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	const size = 50 << 20
	conn := b.dial(portSource)
	conn.Write(binary.BigEndian.AppendUint64(nil, size))
	var before uint64
	eventually(t, "the transfer stalls", func() bool {
		time.Sleep(100 * time.Millisecond)
		now := b.stats.Down.Load()
		stalled := now > 0 && now == before
		before = now
		return stalled
	})
	if before > 4<<20 {
		t.Errorf("took %d bytes from the proxy that nobody reads", before)
	}
	if got, want := digest(t, conn, size), digest(t, random(), size); got != want {
		t.Error("the data is damaged")
	}
}

func TestLinkComesUpInTime(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	path := b.link.Current()
	b.link.set(nil)
	time.AfterFunc(500*time.Millisecond, func() { b.link.set(path) })
	b.dial(portEcho)
}

func TestLinkStaysDown(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	b.link.set(nil)
	start := time.Now()
	if _, err := b.tryDial(portEcho); err == nil || !strings.Contains(err.Error(), "refused") {
		t.Errorf("got %v", err)
	}
	if d := time.Since(start); d < linkTimeout || d > linkTimeout+time.Second {
		t.Errorf("gave up after %v", d)
	}
}

func TestLostLinkResetsFlows(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	life, end := context.WithCancel(t.Context())
	path := *b.link.Current()
	path.Life = life
	b.link.set(&path)
	idle := b.dial(portEcho)
	socket, err := b.tablet.DialUDP(netip.AddrPortFrom(website, 443))
	if err != nil {
		t.Fatal(err)
	}
	socket.Write([]byte("x"))
	eventually(t, "both flows exist", func() bool { return b.stats.TCP.Load() == 1 && b.stats.UDP.Load() == 1 })
	end()
	if _, err := idle.Read(make([]byte, 1)); err == nil || err == io.EOF {
		t.Errorf("got %v, want a reset", err)
	}
	eventually(t, "the flows end", func() bool {
		return b.stats.TCP.Load() == 0 && b.stats.UDP.Load() == 0 && b.phone.Open.Load() == 0
	})
}

func TestFlowLimit(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	var wg sync.WaitGroup
	var open, refused atomic.Int64
	limit := make(chan struct{}, 100)
	for range maxFlows + 50 {
		limit <- struct{}{}
		wg.Go(func() {
			defer func() { <-limit }()
			conn, err := b.tryDial(portSwallow)
			if err != nil {
				refused.Add(1)
				return
			}
			open.Add(1)
			b.Cleanup(func() { conn.Close() })
		})
	}
	wg.Wait()
	if open.Load() != maxFlows || refused.Load() != 50 {
		t.Errorf("%d connections, %d refused", open.Load(), refused.Load())
	}
}

func TestCloseWithOpenFlows(t *testing.T) {
	b := newBed(t, socks.UDPOverTCP)
	goroutines, files := runtime.NumGoroutine(), openFiles(t)
	for range 20 {
		b.start(8500)
		for range 10 {
			io.WriteString(b.dial(portEcho), "x")
		}
		tablet := b.tablet
		go tablet.DialTCP(t.Context(), netip.AddrPortFrom(website, portEcho)) // may be in the middle of its handshake
		for range 10 {
			socket, err := b.tablet.DialUDP(netip.AddrPortFrom(website, 443))
			if err != nil {
				t.Fatal(err)
			}
			socket.Write([]byte("x"))
		}
	}
	start := time.Now()
	b.tunnel.Close()
	b.tablet.Close()
	b.tunnel = nil
	if d := time.Since(start); d > time.Second {
		t.Errorf("closing took %v", d)
	}
	eventually(t, "everything is gone", func() bool {
		return b.stats.TCP.Load() == 0 && b.stats.UDP.Load() == 0 && b.phone.Open.Load() == 0 &&
			runtime.NumGoroutine() < goroutines
	})
	// The read loop of the network stack leaves one descriptor behind each time.
	if now := openFiles(t); now > files+2*20 {
		t.Errorf("%d descriptors more than before", now-files)
	}
}

// openFiles counts the descriptors, except for the pipes that Go keeps for the
// next time that somebody copies from one socket to another, like our phone.
func openFiles(t *testing.T) (count int) {
	files, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		t.Fatal(err)
	}
	for _, file := range files {
		if target, err := os.Readlink("/proc/self/fd/" + file.Name()); err == nil && !strings.HasPrefix(target, "pipe:") {
			count++
		}
	}
	return count
}

func TestBrokenDevice(t *testing.T) {
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_SEQPACKET, 0)
	if err != nil {
		t.Fatal(err)
	}
	broken := make(chan error, 1)
	tunnel, err := Start(Config{
		FD: pair[0], MTU: 1500, Link: &fixedLink{}, Stats: &Stats{},
		DNS:    dnsServer.Addr,
		Broken: func(err error) { broken <- err },
	})
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(pair[1])
	if err := <-broken; err == nil {
		t.Error("no reason given")
	}
	tunnel.Close()
	if err := unix.Close(pair[0]); err != unix.EBADF {
		t.Errorf("the tun device was left open: %v", err)
	}
}

func TestStartFails(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	fd, err := unix.Dup(int(w.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	unix.Close(fd)
	_, err = Start(Config{FD: fd, MTU: 1500, Link: &fixedLink{}, Stats: &Stats{}, DNS: dnsServer.Addr})
	if err == nil {
		t.Error("started on a closed descriptor")
	}
	_ = w.Close()
}

func TestDNSOverTCPServer(t *testing.T) {
	b := newBed(t, socks.UDPNone)
	conn, err := b.tablet.DialTCP(t.Context(), dnsServer)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	for _, name := range []string{"one.example", "two.example"} {
		query := dns.Query(name)
		if err := dns.WriteMessage(conn, query); err != nil {
			t.Fatal(err)
		}
		answer, err := dns.ReadMessage(conn)
		if err != nil || !bytes.Equal(answer, fakephone.Answer(query)) {
			t.Fatalf("got %q, %v", answer, err)
		}
	}
	dns.WriteMessage(conn, []byte("garbage"))
	if _, err := dns.ReadMessage(conn); err != io.EOF {
		t.Errorf("after garbage: %v", err)
	}
}
