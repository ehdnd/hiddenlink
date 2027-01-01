package link

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/socks"
)

const (
	phoneAddr = "192.168.49.50:7890"
	otherAddr = "192.168.49.200:7890"
)

var ap = []netip.Prefix{netip.MustParsePrefix("192.168.49.1/24")}

func config(pass string) Config {
	return Config{Port: 7890, User: "tab", Pass: pass, Resolvers: []netip.AddrPort{
		netip.MustParseAddrPort("1.1.1.1:53"), netip.MustParseAddrPort("8.8.8.8:53"),
	}}
}

// bench runs a Manager on an in-memory network with a virtual clock.
type bench struct {
	*testing.T
	*Manager
	net      *fakephone.Net
	statuses chan Status
	received atomic.Uint64
	uploaded atomic.Uint64
	returns  atomic.Int64
	began    time.Time
}

func run(t *testing.T, test func(b *bench)) {
	t.Helper()
	synctest.Test(t, func(t *testing.T) {
		b := &bench{T: t, net: &fakephone.Net{}, statuses: make(chan Status, 100)}
		b.Manager = NewManager(Options{
			Dialer:   b.net,
			Received: b.received.Load,
			Uploaded: b.uploaded.Load,
			Report:   func(s Status) { b.statuses <- s },
			Returned: func() { b.returns.Add(1) },
			Log:      func(string, string, ...any) {},
		})
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan struct{})
		go func() {
			b.Manager.Run(ctx)
			close(done)
		}()
		b.expect(Idle)
		b.began = time.Now()
		test(b)
		cancel()
		<-done
	})
}

func newPhone(code string) *fakephone.Phone {
	p := &fakephone.Phone{Dial: fakephone.DialDNS}
	p.SetListenPacket(fakephone.ListenInternet)
	p.SetCode(code)
	return p
}

// next returns the next status and how long it took to come.
func (b *bench) next() (Status, time.Duration) {
	b.Helper()
	start := time.Now()
	select {
	case s := <-b.statuses:
		return s, time.Since(start)
	case <-time.After(time.Hour):
		b.Fatal("no status for an hour")
		panic("unreachable")
	}
}

func (b *bench) expect(states ...State) (last Status) {
	b.Helper()
	for _, want := range states {
		s, _ := b.next()
		if s.State != want {
			b.Fatalf("%v after the start: got %+v, want %s", time.Since(b.began), s, want)
		}
		last = s
	}
	return last
}

// expectNothing checks that the state stays the same for a while.
func (b *bench) expectNothing(d time.Duration) {
	b.Helper()
	select {
	case s := <-b.statuses:
		b.Fatalf("%v after the start: unexpected %+v", time.Since(b.began), s)
	case <-time.After(d):
	}
}

func (b *bench) expectWithin(limit time.Duration, want State) Status {
	b.Helper()
	s, took := b.next()
	if s.State != want || took > limit {
		b.Fatalf("got %+v after %v, want %s within %v", s, took, want, limit)
	}
	return s
}

// bringUp connects to a phone and waits until everything about it is known.
func (b *bench) bringUp(addr string, p *fakephone.Phone) *Path {
	b.Helper()
	b.net.Listen(addr, p.ServeConn)
	b.Configure(config("123456"))
	b.SetNets(ap)
	b.expect(Searching)
	if s := b.expect(Up); s.Addr.String() != addr || s.UDP != socks.UDPUnknown {
		b.Fatalf("got %+v", s)
	}
	if s := b.expect(Up); s.UDP != socks.UDPOverTCP {
		b.Fatalf("got %+v", s)
	}
	synctest.Wait()
	path := b.Current()
	if path == nil || path.UDP != socks.UDPOverTCP || !path.Server.Pipelined() || path.Life.Err() != nil {
		b.Fatalf("path %+v", path)
	}
	b.net.Dials()
	return path
}

func TestScan(t *testing.T) {
	run(t, func(b *bench) {
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching)
		time.Sleep(1900 * time.Millisecond) // two batches of 700 ms, and half of the pause
		dials := b.net.Dials()
		if len(dials) != 253 {
			b.Errorf("tried %d addresses, want 253", len(dials))
		}
		for _, last := range []int{0, 1, 255} {
			if addr := fmt.Sprintf("192.168.49.%d:7890", last); dials[netip.MustParseAddrPort(addr)] != 0 {
				b.Errorf("tried %s", addr)
			}
		}
		for addr, n := range dials {
			if n != 1 {
				b.Errorf("tried %v %d times in one round", addr, n)
			}
		}
		if path := b.Current(); path != nil {
			b.Errorf("has a path without a server: %+v", path)
		}
	})
}

func TestRounds(t *testing.T) {
	run(t, func(b *bench) {
		var dials []time.Duration
		b.net.Listen(phoneAddr, func(conn net.Conn) {
			dials = append(dials, time.Since(b.began))
			conn.Close()
		})
		b.Configure(config("123456"))
		b.SetNets([]netip.Prefix{netip.MustParsePrefix("192.168.49.49/30")})
		b.expect(Searching)
		time.Sleep(20 * time.Second)
		synctest.Wait()
		// Each round ends at once, because the only other address is our own.
		want := []time.Duration{0, 1 * time.Second, 3 * time.Second, 7 * time.Second, 12 * time.Second, 17 * time.Second}
		if !slices.Equal(dials, want) {
			b.Errorf("rounds at %v, want %v", dials, want)
		}
		b.SetNets(nil)
		b.expect(Idle)
		dials = nil
		b.began = time.Now()
		b.SetNets([]netip.Prefix{netip.MustParsePrefix("192.168.49.49/30")})
		b.expect(Searching)
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if want := want[:2]; !slices.Equal(dials, want) {
			b.Errorf("rounds after new input at %v, want %v", dials, want)
		}
	})
}

func TestCandidates(t *testing.T) {
	known := netip.MustParseAddrPort(otherAddr)
	for _, test := range []struct {
		nets  string
		port  uint16
		count int
		first string
	}{
		{"192.168.49.1/24", 7890, 253, otherAddr},
		{"192.168.49.1/24", 7891, 253, "192.168.49.2:7891"},
		{"192.168.43.1/24", 7890, 253, "192.168.43.2:7890"},
		{"192.168.49.1/24 192.168.49.2/24", 7890, 252, otherAddr},
		{"192.168.49.1/24 10.0.0.1/30", 7890, 254, otherAddr},
		{"192.168.48.1/22", 7890, 1021, otherAddr},
		{"10.1.2.3/8", 7890, 253, "10.1.2.1:7890"},
		{"10.0.0.0/31", 7890, 1, "10.0.0.1:7890"},
		{"255.255.255.254/31", 7890, 1, "255.255.255.255:7890"},
		{"10.0.0.1/32", 7890, 0, ""},
	} {
		in := input{Config: Config{Port: test.port}}
		for net := range strings.FieldsSeq(test.nets) {
			in.nets = append(in.nets, netip.MustParsePrefix(net))
		}
		list := in.candidates(known)
		if len(list) != test.count || len(list) > 0 && list[0].String() != test.first {
			t.Errorf("%s: %d candidates, starting with %v; want %d, starting with %s",
				test.nets, len(list), list[:min(1, len(list))], test.count, test.first)
		}
	}
}

func TestNetsBeforeConfig(t *testing.T) {
	run(t, func(b *bench) {
		b.SetNets(ap)
		b.expectNothing(time.Minute)
		b.Configure(config("123456"))
		b.expect(Searching)
	})
}

func TestUp(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		waited := make(chan *Path, 1)
		go func() {
			path, _ := b.Wait(b.Context())
			waited <- path
		}()
		synctest.Wait()
		b.bringUp(phoneAddr, p)
		if path := <-waited; path == nil || path.Server.Addr.String() != phoneAddr {
			b.Errorf("Wait returned %+v", path)
		}
		b.expectNothing(9 * time.Second)
	})
}

func TestWaitGivesUp(t *testing.T) {
	run(t, func(b *bench) {
		ctx, cancel := context.WithTimeout(b.Context(), 5*time.Second)
		defer cancel()
		if path, err := b.Wait(ctx); path != nil || err != context.DeadlineExceeded {
			b.Errorf("got %v, %v", path, err)
		}
	})
}

func TestWrongCodeThenRight(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.net.Listen(phoneAddr, p.ServeConn)
		b.Configure(config("")) // not paired yet
		b.SetNets(ap)
		b.expect(Searching)
		if s := b.expect(AuthFailed); s.Addr.String() != phoneAddr {
			b.Errorf("got %+v", s)
		}
		b.expectNothing(20 * time.Second)
		if n := p.Rejected.Load(); n != 0 {
			b.Errorf("sent %d codes without having one", n)
		}

		b.Configure(config("654321"))
		b.expectWithin(0, Searching)
		b.expectWithin(2*time.Second, AuthFailed)
		before := p.Rejected.Load()
		b.expectNothing(26 * time.Second)
		if n := p.Rejected.Load() - before; n < 3 || n > 5 {
			b.Errorf("%d attempts in 26 s, want one every 5 s after each round", n)
		}

		b.Configure(config("123456"))
		b.expectWithin(0, Searching)
		b.expectWithin(100*time.Millisecond, Up)
	})
}

// The app shows that it is checking the code; it must hear the result even if
// that is the same as before.
func TestSameWrongCodeAgain(t *testing.T) {
	run(t, func(b *bench) {
		b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
		b.Configure(config("654321"))
		b.SetNets(ap)
		b.expect(Searching, AuthFailed)
		b.Configure(config("654321"))
		b.expect(Searching, AuthFailed)
	})
}

func TestNewCodeOnThePhone(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		p.SetCode("222222")
		b.expectWithin(checkInterval, Searching)
		b.expect(AuthFailed)
		b.Configure(config("222222"))
		b.expect(Searching, Up)
	})
}

func TestIgnoresOthers(t *testing.T) {
	for name, test := range map[string]struct {
		serve func(net.Conn)
		why   Why
		hint  string
	}{
		"closed port": {nil, Refused, "192.168.49.7 is there, but nothing listens on port 7890"},
		"silent": {func(conn net.Conn) { io.Copy(io.Discard, conn) },
			Silent, "192.168.49.7:7890: the server accepts connections but does not answer"},
		"web server": {func(conn net.Conn) {
			conn.Read(make([]byte, 100))
			io.WriteString(conn, "HTTP/1.1 400 Bad Request\r\n\r\n")
			conn.Close()
		}, Silent, "192.168.49.7:7890: the server does not speak SOCKS5"},
		"closes at once": {func(conn net.Conn) {
			conn.Read(make([]byte, 100))
			conn.Close()
		}, Closed, "192.168.49.7:7890: the server closes the connection without an answer"},
		"blocks codes": {refuseCodes,
			Blocked, "192.168.49.7:7890: the server closes the connection instead of checking the code"},
	} {
		t.Run(name, func(t *testing.T) {
			run(t, func(b *bench) {
				b.net.Listen("192.168.49.7:7890", test.serve)
				b.net.Listen("192.168.49.8:7890", nil) // a hint of less weight
				b.Configure(config("123456"))
				b.SetNets(ap)
				b.expect(Searching)
				if s := b.expect(Searching); s.Why != test.why || s.Msg != test.hint {
					b.Errorf("%q, %q, want %q, %q", s.Why, s.Msg, test.why, test.hint)
				}
				b.expectNothing(30 * time.Second)
				b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
				b.expectWithin(10*time.Second, Up)
			})
		})
	}
}

// refuseCodes serves like a phone that got too many wrong codes.
func refuseCodes(conn net.Conn) {
	conn.Read(make([]byte, 100))
	conn.Write([]byte{5, 2})
	conn.Read(make([]byte, 100))
	conn.Close()
}

// The app that the user opens, and the code that they renew, make the reason go away.
func TestReasonGoesAway(t *testing.T) {
	run(t, func(b *bench) {
		why := func(want Why) {
			b.Helper()
			if s := b.expect(Searching); s.Why != want {
				b.Fatalf("%q, want %q", s.Why, want)
			}
		}
		b.Configure(config("654321"))
		b.SetNets(ap)
		why("")
		b.expectNothing(30 * time.Second)
		b.net.Listen(phoneAddr, nil) // the phone joins the Wi-Fi
		why(Refused)
		time.Sleep(time.Minute)
		b.net.Listen(phoneAddr, refuseCodes)
		why(Blocked)
		b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
		if s := b.expect(AuthFailed); s.Why != "" {
			b.Errorf("still says %q", s.Why)
		}
		b.net.Listen(phoneAddr, refuseCodes)
		why(Blocked)
		b.net.Remove(phoneAddr) // the phone leaves
		why("")
	})
}

// lateDialer makes one host answer late.
type lateDialer struct {
	*fakephone.Net
	addr  string
	delay *atomic.Int64
}

func (d lateDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	if addr == d.addr {
		select {
		case <-time.After(time.Duration(d.delay.Load())):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return d.Net.DialContext(ctx, network, addr)
}

// The reason must not come and go because packets get lost on a weak link.
func TestReasonStays(t *testing.T) {
	run(t, func(b *bench) {
		var delay atomic.Int64
		b.Dialer = lateDialer{b.net, phoneAddr, &delay}
		b.net.Listen(phoneAddr, nil)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching)
		if s := b.expect(Searching); s.Why != Refused {
			b.Fatalf("got %+v", s)
		}
		delay.Store(int64(1100 * time.Millisecond)) // the system tries a second time after a second
		b.expectNothing(time.Minute)
	})
}

// The user sees that the app on the phone is off, and starts it.
func TestAppStarts(t *testing.T) {
	run(t, func(b *bench) {
		b.net.Listen(phoneAddr, nil)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching, Searching)
		b.expectNothing(57*time.Second + 300*time.Millisecond) // between two rounds
		b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
		b.expectWithin(watchPause, Up)
	})
}

// Another device on the Wi-Fi tells nothing about a phone that is away, and must
// not keep us from looking out for it.
func TestNeighbour(t *testing.T) {
	for name, serve := range map[string]func(net.Conn){
		"closed port":  nil,
		"silent":       func(conn net.Conn) { io.Copy(io.Discard, conn) },
		"blocks codes": refuseCodes,
	} {
		t.Run(name, func(t *testing.T) {
			run(t, func(b *bench) {
				p := newPhone("123456")
				b.net.Listen("192.168.49.7:7890", serve)
				b.bringUp(phoneAddr, p)
				b.net.Remove(phoneAddr)
				b.expect(Searching)
				if s := b.expect(Searching); s.Why != "" {
					b.Errorf("says %q", s.Why)
				}
				b.expectNothing(57*time.Second + 300*time.Millisecond)
				b.net.Listen(phoneAddr, p.ServeConn)
				b.expectWithin(watchPause, Up)
			})
		})
	}
}

// Something that takes connections but does not serve must not make the search
// go round and round.
func TestUselessServer(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		b.net.Listen(phoneAddr, func(conn net.Conn) {
			conn.Read(make([]byte, 100))
			conn.Write([]byte{5, 2, 1}) // followed by something odd
			conn.Close()
		})
		b.expect(Searching)
		b.net.Dials()
		time.Sleep(time.Minute)
		if n := b.net.Dials()[netip.MustParseAddrPort(phoneAddr)]; n > 20 {
			b.Errorf("tried %d times in a minute", n)
		}
	})
}

// failingDialer fails like a system that cannot even try.
type failingDialer syscall.Errno

func (d failingDialer) DialContext(context.Context, string, string) (net.Conn, error) {
	return nil, &net.OpError{Op: "dial", Err: os.NewSyscallError("connect", syscall.Errno(d))}
}

func TestSystemErrors(t *testing.T) {
	for errno, want := range map[syscall.Errno]string{
		syscall.EPERM:        "the system denies access to the local network",
		syscall.ENETUNREACH:  "192.168.49.100:7890: network is unreachable", // the first one in the order of the alphabet
		syscall.EHOSTUNREACH: "",
		syscall.ETIMEDOUT:    "",
	} {
		t.Run(errno.Error(), func(t *testing.T) {
			run(t, func(b *bench) {
				b.Dialer = failingDialer(errno)
				b.Configure(config("123456"))
				b.SetNets(ap)
				if s := b.expect(Searching); want != "" {
					s = b.expect(Searching)
					if s.Why != "" || s.Msg != want {
						b.Errorf("%q, %q, want %q", s.Why, s.Msg, want)
					}
				}
				b.expectNothing(30 * time.Second)
			})
		})
	}
}

func TestThirdPartyProxy(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("") // no authentication
		p.SetUoT(false)
		p.NoPipelining = true
		b.net.Listen(phoneAddr, p.ServeConn)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching, Up)
		if s := b.expect(Up); s.UDP != socks.UDPNone {
			b.Errorf("got %+v", s)
		}
		time.Sleep(5 * time.Second)
		if b.Current().Server.Pipelined() {
			b.Error("uses pipelining, which the server cannot take")
		}

		p.SetUoT(true)
		if s := b.expectWithin(learnInterval, Up); s.UDP != socks.UDPOverTCP {
			b.Errorf("got %+v", s)
		}
	})
}

func TestUDPThatSwallowsEverything(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		p.SetListenPacket(fakephone.ListenNothing)
		b.net.Listen(phoneAddr, p.ServeConn)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching)
		b.expectWithin(0, Up) // is not delayed by the UDP probe
		s, took := b.next()
		if s.State != Up || s.UDP != socks.UDPNone || took != udpTimeout {
			b.Errorf("got %+v after %v", s, took)
		}
	})
}

func TestUDPDoubt(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		time.Sleep(doubtInterval)
		p.SetUoT(false)
		b.DoubtUDP()
		if s := b.expectWithin(udpTimeout, Up); s.UDP != socks.UDPNone {
			b.Errorf("got %+v", s)
		}
	})
}

func TestIdleHealthChecks(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		requests, logins := p.Requests.Load(), p.Logins.Load()
		time.Sleep(65 * time.Second)
		if n := p.Requests.Load() - requests; n != 1 {
			b.Errorf("%d internet probes in 65 s, want 1", n)
		}
		if n := p.Logins.Load() - logins; n != 6 {
			b.Errorf("%d checks in 65 s, want 6", n)
		}
	})
}

func TestNoHealthChecksWhileBusy(t *testing.T) {
	run(t, func(b *bench) {
		b.bringUp(phoneAddr, newPhone("123456"))
		for range 100 {
			b.received.Add(1000)
			time.Sleep(3 * time.Second)
		}
		if dials := b.net.Dials(); len(dials) != 0 {
			b.Errorf("checked although data arrived: %v", dials)
		}
	})
}

func TestDisappearsAndReturns(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		path := b.bringUp(phoneAddr, p)
		b.net.Remove(phoneAddr)
		// The next check within 10 s, two attempts of 3 s and a second between them.
		b.expectWithin(17*time.Second, Searching)
		if b.Current() != nil {
			b.Error("still has a path")
		}
		b.expectNothing(graceTime - 11*time.Second)
		if n := b.returns.Load(); n != 0 {
			b.Errorf("returned %d times before it returned", n)
		}
		b.net.Listen(phoneAddr, p.ServeConn)
		b.expectWithin(knownTimeout, Up)
		if b.Current().Life != path.Life {
			b.Error("the same server came back, but its old connections are given up")
		}
		if n := b.returns.Load(); n != 1 {
			b.Errorf("returned %d times, want once", n)
		}
	})
}

func TestStaysAwayTooLong(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		path := b.bringUp(phoneAddr, p)
		b.net.Remove(phoneAddr)
		b.expect(Searching)
		b.expectNothing(graceTime + time.Second)
		if path.Life.Err() == nil {
			b.Error("old connections are still kept")
		}
		b.net.Listen(phoneAddr, p.ServeConn)
		b.expectWithin(10*time.Second, Up)
		if b.Current().Life.Err() != nil {
			b.Error("new connections are given up at once")
		}
		b.expectWithin(udpTimeout, Up) // with UDP
		b.expectNothing(2 * graceTime)
		if b.Current().Life.Err() != nil {
			b.Error("new connections are given up later")
		}
	})
}

func TestOneMissIsForgiven(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		time.Sleep(9 * time.Second)
		b.net.Remove(phoneAddr)
		time.Sleep(4500 * time.Millisecond) // in the pause after the first miss
		b.net.Listen(phoneAddr, p.ServeConn)
		b.expectNothing(40 * time.Second)
		if n := b.returns.Load(); n != 1 {
			b.Errorf("returned %d times, want once", n)
		}
	})
}

func TestTrafficNoticesTheLoss(t *testing.T) {
	run(t, func(b *bench) {
		path := b.bringUp(phoneAddr, newPhone("123456"))
		time.Sleep(time.Second)
		b.net.Remove(phoneAddr)
		go path.Server.Connect(b.Context(), netip.MustParseAddrPort("192.0.2.1:80"))
		b.expectWithin(7*time.Second, Searching) // 4 s for the traffic, 3 s for the check
	})
}

func TestTrafficFailsButServerIsFine(t *testing.T) {
	run(t, func(b *bench) {
		b.bringUp(phoneAddr, newPhone("123456"))
		for range 100 {
			b.doubt(io.EOF)
			time.Sleep(10 * time.Millisecond)
		}
		b.expectNothing(0)
		synctest.Wait()
		if n := b.returns.Load(); n == 0 || n > 2 {
			b.Errorf("returned %d times after doubts within a second", n)
		}
		total := 0
		for _, n := range b.net.Dials() {
			total += n
		}
		if total > 2 {
			b.Errorf("%d checks within a second", total)
		}
	})
}

func TestNewAddress(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		path := b.bringUp(phoneAddr, p)
		b.net.Remove(phoneAddr)
		b.net.Listen(otherAddr, p.ServeConn)
		b.expect(Searching)
		if s := b.expectWithin(time.Second, Up); s.Addr.String() != otherAddr {
			b.Errorf("got %+v", s)
		}
		if path.Life.Err() == nil {
			b.Error("connections through the old address are kept")
		}
	})
}

func TestNewSubnet(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		path := b.bringUp(phoneAddr, p)
		b.net.Remove(phoneAddr)
		b.net.Listen("192.168.201.77:7890", p.ServeConn)
		b.SetNets([]netip.Prefix{netip.MustParsePrefix("192.168.201.1/24")})
		b.expectWithin(0, Searching)
		if path.Life.Err() == nil {
			b.Error("connections into the old network are kept")
		}
		if s := b.expectWithin(time.Second, Up); s.Addr.String() != "192.168.201.77:7890" {
			b.Errorf("got %+v", s)
		}
	})
}

func TestAccessPointGone(t *testing.T) {
	run(t, func(b *bench) {
		path := b.bringUp(phoneAddr, newPhone("123456"))
		b.SetNets(nil)
		b.expectWithin(0, Idle)
		if b.Current() != nil || path.Life.Err() == nil {
			b.Error("the path is still there")
		}
		b.net.Dials()
		b.expectNothing(time.Minute)
		if dials := b.net.Dials(); len(dials) != 0 {
			b.Errorf("searches without a network: %v", dials)
		}
	})
}

func TestSameNetsAgain(t *testing.T) {
	run(t, func(b *bench) {
		b.bringUp(phoneAddr, newPhone("123456"))
		b.SetNets(slices.Clone(ap))
		b.expectNothing(time.Second)
		if dials := b.net.Dials(); len(dials) != 0 {
			b.Errorf("checked without a reason: %v", dials)
		}
	})
}

func TestNewResolvers(t *testing.T) {
	run(t, func(b *bench) {
		path := b.bringUp(phoneAddr, newPhone("123456"))
		c := config("123456")
		c.Resolvers = []netip.AddrPort{netip.MustParseAddrPort("9.9.9.9:53")}
		b.Configure(c)
		synctest.Wait()
		now := b.Current()
		if !slices.Equal(now.Resolvers, c.Resolvers) || now.Server != path.Server || now.Life != path.Life {
			b.Errorf("got %+v", now)
		}
		b.expectNothing(time.Second)

		c.Resolvers = nil
		b.Configure(c)
		b.expect(NoInternet)
	})
}

func TestNewPort(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		b.net.Listen("192.168.49.50:1080", p.ServeConn)
		c := config("123456")
		c.Port = 1080
		b.Configure(c)
		b.expect(Searching)
		if s := b.expect(Up); s.Addr.String() != "192.168.49.50:1080" {
			b.Errorf("got %+v", s)
		}
	})
}

func TestFixedAddress(t *testing.T) {
	run(t, func(b *bench) {
		b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
		b.net.Listen("10.9.8.7:1080", newPhone("123456").ServeConn)
		c := config("123456")
		c.Fixed = netip.MustParseAddrPort("10.9.8.7:1080")
		b.Configure(c) // without any nets
		b.expect(Searching)
		if s := b.expect(Up); s.Addr != c.Fixed {
			b.Errorf("got %+v", s)
		}
		b.SetNets(ap)
		b.expect(Up) // UDP is known now
		synctest.Wait()
		if dials := b.net.Dials(); len(dials) != 1 {
			b.Errorf("tried other addresses: %v", dials)
		}
	})
}

func TestNoInternetAndBack(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		p.SetOffline(true)
		b.net.Listen(phoneAddr, p.ServeConn)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching)
		s := b.expect(NoInternet)
		if s.Addr.String() != phoneAddr || s.Msg != "the server refused the request with code 3" {
			b.Errorf("got %+v", s)
		}
		if b.Current() != nil {
			b.Error("has a path without internet")
		}
		b.expectNothing(time.Minute)
		p.SetOffline(false)
		b.expectWithin(offlineInterval, Up)

		b.expect(Up) // UDP is known now
		path := b.Current()
		p.SetOffline(true)
		path.Server.Connect(b.Context(), netip.MustParseAddrPort("192.0.2.1:80"))
		b.expectWithin(offlineInterval+time.Second, NoInternet)
		if path.Life.Err() != nil {
			b.Error("connections are given up, although the server is there")
		}
		p.SetOffline(false)
		if s := b.expectWithin(offlineInterval, Up); s.UDP != socks.UDPOverTCP {
			b.Errorf("forgot how UDP works: %+v", s)
		}
	})
}

func TestIdleLossOfInternet(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		b.bringUp(phoneAddr, p)
		p.SetOffline(true)
		b.expectWithin(internetInterval+checkInterval, NoInternet)
	})
}

func TestUploadThatFillsTheUplink(t *testing.T) {
	run(t, func(b *bench) {
		var full atomic.Bool
		p := newPhone("123456")
		p.Dial = func(target netip.AddrPort) (net.Conn, error) {
			if !full.Load() {
				return fakephone.DialDNS(target)
			}
			near, far := net.Pipe()
			go io.Copy(io.Discard, far) // the query waits behind the upload
			return near, nil
		}
		b.bringUp(phoneAddr, p)
		full.Store(true)
		uploading, stop := context.WithCancel(b.Context())
		go func() {
			for uploading.Err() == nil {
				b.uploaded.Add(8000)
				time.Sleep(time.Second)
			}
		}()
		b.expectNothing(5 * time.Minute)
		if b.returns.Load() == 0 {
			b.Error("the phone may have been away while the probe failed, but nobody heard of it")
		}
		stop()
		b.expectWithin(internetInterval+checkInterval, NoInternet)
	})
}

// Nothing new gets through in time while many downloads fill a weak link.
func TestDownloadsThatFillTheDownlink(t *testing.T) {
	for name, failure := range map[string]error{
		"no answer":    os.ErrDeadlineExceeded,
		"no way there": socks.NetworkUnreachable,
	} {
		t.Run(name, func(t *testing.T) {
			run(t, func(b *bench) {
				b.bringUp(phoneAddr, newPhone("123456"))
				b.net.Remove(phoneAddr)
				downloading, stop := context.WithCancel(b.Context())
				go func() {
					for downloading.Err() == nil {
						b.received.Add(8000)
						b.doubt(failure)
						time.Sleep(time.Second)
					}
				}()
				b.expectNothing(5 * time.Minute)
				if b.returns.Load() == 0 {
					b.Error("the phone may have been away while the check failed, but nobody heard of it")
				}
				stop()
				// The next check still hears of the data, and the one after it has two attempts.
				b.expectWithin(2*checkInterval+2*knownTimeout+recheckInterval, Searching)
			})
		})
	}
}

// The phone answers, but what it asks on the internet waits behind the downloads.
func TestDownloadsThatDelayTheProbe(t *testing.T) {
	run(t, func(b *bench) {
		var full atomic.Bool
		p := newPhone("123456")
		p.Dial = func(target netip.AddrPort) (net.Conn, error) {
			if !full.Load() {
				return fakephone.DialDNS(target)
			}
			near, far := net.Pipe()
			go io.Copy(io.Discard, far)
			return near, nil
		}
		b.bringUp(phoneAddr, p)
		full.Store(true)
		downloading, stop := context.WithCancel(b.Context())
		go func() {
			for downloading.Err() == nil {
				b.received.Add(8000)
				b.doubt(socks.NetworkUnreachable)
				time.Sleep(time.Second)
			}
		}()
		b.expectNothing(5 * time.Minute)
		stop()
		b.expectWithin(internetInterval+checkInterval, NoInternet)
	})
}

// Apps keep sending a little on open connections when the internet is gone.
func TestLossWhileAppsKeepSending(t *testing.T) {
	stalled := func(netip.AddrPort) (net.Conn, error) {
		near, far := net.Pipe()
		go io.Copy(io.Discard, far)
		return near, nil
	}
	refused := func(netip.AddrPort) (net.Conn, error) { return nil, fakephone.Refusal(3) }
	for _, c := range []struct {
		name  string
		dial  func(netip.AddrPort) (net.Conn, error)
		bytes uint64 // every 100 ms
	}{
		{"small messages, nothing answers", stalled, 40},
		{"upload, the phone has no route", refused, 8000},
	} {
		t.Run(c.name, func(t *testing.T) {
			run(t, func(b *bench) {
				var lost atomic.Bool
				p := newPhone("123456")
				p.Dial = func(target netip.AddrPort) (net.Conn, error) {
					if lost.Load() {
						return c.dial(target)
					}
					return fakephone.DialDNS(target)
				}
				b.bringUp(phoneAddr, p)
				lost.Store(true)
				sending, stop := context.WithCancel(b.Context())
				go func() {
					for sending.Err() == nil {
						b.uploaded.Add(c.bytes)
						time.Sleep(100 * time.Millisecond)
					}
				}()
				b.expectWithin(internetInterval+2*checkInterval, NoInternet)
				stop()
				time.Sleep(time.Second)
			})
		})
	}
}

func TestLossWhileThereIsNoInternet(t *testing.T) {
	run(t, func(b *bench) {
		p := newPhone("123456")
		p.SetOffline(true)
		b.net.Listen(phoneAddr, p.ServeConn)
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching, NoInternet)
		b.net.Remove(phoneAddr)
		b.expectWithin(25*time.Second, Searching)
	})
}

func TestInputInterruptsTheSearch(t *testing.T) {
	run(t, func(b *bench) {
		b.Configure(config("123456"))
		b.SetNets(ap)
		b.expect(Searching)
		time.Sleep(100 * time.Millisecond) // in the middle of a round
		b.net.Listen("192.168.43.99:7890", newPhone("123456").ServeConn)
		b.SetNets([]netip.Prefix{netip.MustParsePrefix("192.168.43.1/24")})
		b.expectWithin(scanTimeout, Up)
	})
}

// The status goes to the app and from there maybe into a log.
func TestNoSecretsInMessages(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var lines []string
		network := &fakephone.Net{}
		m := NewManager(Options{
			Dialer:   network,
			Received: func() uint64 { return 0 },
			Uploaded: func() uint64 { return 0 },
			Report:   func(s Status) { lines = append(lines, fmt.Sprintf("%+v", s)) },
			Returned: func() {},
			Log:      func(_, format string, args ...any) { lines = append(lines, fmt.Sprintf(format, args...)) },
		})
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan struct{})
		go func() {
			m.Run(ctx)
			close(done)
		}()
		p := newPhone("123456")
		network.Listen(phoneAddr, p.ServeConn)
		m.Configure(config("987654"))
		m.SetNets(ap)
		time.Sleep(30 * time.Second)
		m.Configure(config("123456"))
		time.Sleep(30 * time.Second)
		network.Remove(phoneAddr)
		time.Sleep(30 * time.Second)
		cancel()
		<-done
		if len(lines) < 5 {
			t.Errorf("only %d lines", len(lines))
		}
		for _, line := range lines {
			for _, secret := range []string{"987654", "123456", probeName} {
				if strings.Contains(line, secret) {
					t.Errorf("%q contains %q", line, secret)
				}
			}
		}
	})
}
