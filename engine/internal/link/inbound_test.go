package link

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"testing"
	"testing/synctest"
	"time"

	"hiddenlink/engine/internal/socks"
)

// inbox stands for the connections that a phone has made. Whoever serves one of
// them is sent through the channel.
type inbox chan func(net.Conn)

func (c inbox) DialContext(ctx context.Context, network, _ string) (net.Conn, error) {
	if network != "tcp4" {
		return nil, errors.ErrUnsupported
	}
	select {
	case serve := <-c:
		near, far := net.Pipe()
		go serve(far)
		return near, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// connect lets a phone connect again and again, until the returned function is called.
func (c inbox) connect(b *bench, serve func(net.Conn)) (leave func()) {
	ctx, cancel := context.WithCancel(b.Context())
	go func() {
		for {
			select {
			case c <- serve:
			case <-ctx.Done():
				return
			}
		}
	}()
	return cancel
}

func inboundConfig(dialer socks.Dialer) Config {
	c := config("")
	c.Inbound = dialer
	return c
}

// expectPhone waits until everything about a phone that has connected is known.
func (b *bench) expectPhone() *Path {
	b.Helper()
	if s := b.expectWithin(200*time.Millisecond, Up); s.Addr.IsValid() || s.Msg != "" {
		b.Errorf("up at first: %+v", s)
	}
	if s := b.expect(Up); s.UDP != socks.UDPOverTCP {
		b.Errorf("up with UDP: %+v", s)
	}
	synctest.Wait()
	path := b.Current()
	if path == nil || !path.Server.Framed || !path.Server.Pipelined() || path.UDP != socks.UDPOverTCP {
		b.Fatalf("path %+v", path)
	}
	return path
}

func TestPhoneConnects(t *testing.T) {
	run(t, func(b *bench) {
		phone, conns := newPhone(""), make(inbox)
		b.Configure(inboundConfig(conns)) // that there is no network does not matter
		b.expect(Searching)
		b.expectNothing(time.Hour)
		leave := conns.connect(b, phone.ServeConn)
		path := b.expectPhone()
		b.SetNets(ap)
		b.SetNets(nil)
		b.expectNothing(time.Hour)
		if d := b.net.Dials(); len(d) > 0 {
			b.Errorf("dialed %v", d)
		}

		leave()
		s := b.expectWithin(checkInterval+recheckInterval+2*knownTimeout, Searching)
		if s.Msg != "" || path.Life.Err() != nil {
			b.Errorf("right after the loss: %+v, %v", s, path.Life.Err())
		}
		b.expectNothing(graceTime / 2)
		conns.connect(b, phone.ServeConn)
		if again := b.expectPhone(); again.Life != path.Life {
			b.Error("gave up connections that may still work")
		}
	})
}

func TestPhoneLeavesDeadConnectionsBehind(t *testing.T) {
	run(t, func(b *bench) {
		phone, conns := newPhone(""), make(inbox)
		b.Configure(inboundConfig(conns))
		b.expect(Searching)
		go func() {
			for range 3 {
				conns <- func(net.Conn) {} // its phone is gone
			}
			for range 20 {
				conns <- func(c net.Conn) { c.Close() } // its phone was started again
			}
			conns.connect(b, phone.ServeConn)
		}()
		b.expectWithin(15*time.Second, Up)
		b.expect(Up)
	})
}

func TestStrangePhoneConnects(t *testing.T) {
	for want, serve := range map[string]func(net.Conn){
		"the phone has connected, but the server does not speak SOCKS5": func(c net.Conn) {
			go io.Copy(io.Discard, c)
			io.WriteString(c, "HTTP/1.1 400 Bad Request\r\n\r\n")
		},
		"the phone has connected, but the server refused the credentials": newPhone("123456").ServeConn,
	} {
		run(t, func(b *bench) {
			conns, count := make(inbox), 0
			b.Configure(inboundConfig(conns))
			b.expect(Searching)
			conns.connect(b, func(c net.Conn) { count++; serve(c) })
			if s := b.expect(Searching); s.Msg != want {
				b.Errorf("got %q, want %q", s.Msg, want)
			}
			b.expectNothing(20 * time.Second)
			synctest.Wait()
			if count > 7 {
				b.Errorf("tried %d times in 20 s", count)
			}
		})
	}
}

// Another listener means that the app starts over, for example with a new key.
func TestAnotherListener(t *testing.T) {
	run(t, func(b *bench) {
		first, second := make(inbox), make(inbox)
		b.Configure(inboundConfig(first))
		b.expect(Searching)
		first.connect(b, newPhone("").ServeConn)
		path := b.expectPhone()
		b.Configure(inboundConfig(first))
		b.expectNothing(time.Second)
		if b.Current().Server != path.Server {
			b.Error("the same listener was taken for another one")
		}

		b.Configure(inboundConfig(second))
		b.expect(Searching)
		if path.Life.Err() == nil {
			b.Error("kept the connections of the listener before")
		}
		second.connect(b, newPhone("").ServeConn)
		path = b.expectPhone()

		b.SetNets(ap)
		b.net.Listen(phoneAddr, newPhone("123456").ServeConn)
		b.Configure(config("123456"))
		b.expect(Searching)
		if s := b.expect(Up); s.Addr != netip.MustParseAddrPort(phoneAddr) || path.Life.Err() == nil {
			b.Errorf("without a listener: %+v, %v", s, path.Life.Err())
		}
		b.expect(Up)
		if b.Current().Server.Framed {
			b.Error("marks the ends of streams that end by themselves")
		}
		b.Configure(inboundConfig(second))
		b.expect(Searching)
		b.expectPhone()
	})
}
