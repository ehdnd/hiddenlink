// Package inbound turns the way to the phone around. On the link that AirDrop
// opens, the tablet lets no app start a connection, but one that the phone has
// made carries data in both directions. So the phone always keeps a few spare
// connections open, and whoever wants to dial it takes one of them.
//
// Nothing on that link is encrypted, and anybody nearby can join it. Hence TLS:
// the phone knows our key from the QR code on the tablet, and shows that it has
// seen the same code by sending the secret from it.
package inbound

import (
	"context"
	"crypto/subtle"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/netip"
	"slices"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

const (
	helloVersion = 1
	helloTimeout = 10 * time.Second
	maxGreeting  = 32 // connections that have not said who they are
	maxSpare     = 64

	logInterval = 10 * time.Second
)

var (
	errFarAway  = errors.New("it is not on the link")
	errTooMany  = errors.New("too many at once")
	errStranger = errors.New("it does not know the secret")
)

// Config says how to listen.
type Config struct {
	Net    net.ListenConfig
	Port   uint16 // another one has to do if this one is taken
	TLS    *tls.Config
	Secret []byte // what the phone has to say
	Log    func(level, format string, args ...any)
}

// Listener is a dialer, as far as the rest of the engine is concerned.
type Listener struct {
	config   Config
	listener *net.TCPListener
	done     chan struct{} // closed by Close

	mu       sync.Mutex
	greeting []*net.TCPConn // the newest one is the last, here and below
	spare    []*tls.Conn
	arrived  chan struct{} // closed when there is a new spare one
	news     tally
}

// Listen starts to take connections.
func Listen(config Config) (*Listener, error) {
	any6 := netip.IPv6Unspecified()
	socket, err := config.Net.Listen(context.Background(), "tcp", netip.AddrPortFrom(any6, config.Port).String())
	if errors.Is(err, unix.EADDRINUSE) {
		socket, err = config.Net.Listen(context.Background(), "tcp", netip.AddrPortFrom(any6, 0).String())
	}
	if err != nil {
		return nil, err
	}
	l := &Listener{
		config:   config,
		listener: socket.(*net.TCPListener),
		done:     make(chan struct{}),
		arrived:  make(chan struct{}),
	}
	go l.accept()
	go l.report()
	return l, nil
}

// Port returns where the phone can connect to.
func (l *Listener) Port() uint16 { return l.listener.Addr().(*net.TCPAddr).AddrPort().Port() }

// Close gives up the spare connections. The others go on.
func (l *Listener) Close() {
	l.listener.Close()
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.isClosed() {
		return
	}
	close(l.done)
	for _, conn := range l.spare {
		conn.NetConn().Close()
	}
	l.spare = nil
}

func (l *Listener) isClosed() bool {
	select {
	case <-l.done:
		return true
	default:
		return false
	}
}

func (l *Listener) accept() {
	for {
		conn, err := l.listener.AcceptTCP()
		if errors.Is(err, net.ErrClosed) {
			return
		}
		if err != nil { // like too many open files
			time.Sleep(100 * time.Millisecond)
			continue
		}
		if !isNeighbor(conn.RemoteAddr().(*net.TCPAddr).AddrPort().Addr()) {
			l.refuse(conn, errFarAway)
			continue
		}
		l.expect(conn)
		go l.greet(conn)
	}
}

// expect makes room for a connection that has not said who it is yet. The
// longer one keeps silent, the less it looks like the phone.
func (l *Listener) expect(conn *net.TCPConn) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.greeting) == maxGreeting {
		l.greeting[0].Close()
		l.greeting = l.greeting[1:]
	}
	l.greeting = append(l.greeting, conn)
}

// forget reports whether conn still had its place among the silent ones.
func (l *Listener) forget(conn *net.TCPConn) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	i := slices.Index(l.greeting, conn)
	if i < 0 {
		return false
	}
	l.greeting = slices.Delete(l.greeting, i, i+1)
	return true
}

func (l *Listener) refuse(conn net.Conn, why error) {
	conn.Close()
	l.note(func(news *tally) {
		news.refused++
		news.refusal = describe(why)
	})
}

// isNeighbor reports whether addr is one hop away, or on the tablet itself. The
// link has no other addresses.
func isNeighbor(addr netip.Addr) bool {
	addr = addr.Unmap()
	return addr.IsLinkLocalUnicast() || addr.IsLoopback()
}

func (l *Listener) greet(tcp *net.TCPConn) {
	conn := tls.Server(tcp, l.config.TLS)
	conn.SetDeadline(time.Now().Add(helloTimeout))
	hello := make([]byte, 1+len(l.config.Secret))
	_, err := io.ReadFull(conn, hello)
	if !l.forget(tcp) {
		err = errTooMany
	}
	if err == nil && (hello[0] != helloVersion || subtle.ConstantTimeCompare(hello[1:], l.config.Secret) != 1) {
		err = errStranger
	}
	if err != nil {
		l.refuse(tcp, err)
		return
	}
	conn.SetDeadline(time.Time{})
	l.add(conn)
}

func (l *Listener) add(conn *tls.Conn) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.isClosed() {
		conn.NetConn().Close()
		return
	}
	if len(l.spare) == maxSpare {
		l.spare[0].NetConn().Close()
		l.spare = l.spare[1:]
		l.news.dropped++
	}
	l.spare = append(l.spare, conn)
	l.news.arrived++
	close(l.arrived)
	l.arrived = make(chan struct{})
}

// DialContext hands out the newest spare connection, because older ones may be
// left from a link that is gone. Without one it waits for the phone.
func (l *Listener) DialContext(ctx context.Context, network, _ string) (net.Conn, error) {
	if network != "tcp4" {
		return nil, errors.ErrUnsupported
	}
	start := time.Now()
	for {
		conn, arrived := l.take()
		if conn != nil {
			l.note(func(news *tally) {
				news.used++
				news.wait = max(news.wait, time.Since(start))
			})
			return conn, nil
		}
		select {
		case <-arrived:
		case <-l.done:
			return nil, net.ErrClosed
		case <-ctx.Done():
			l.note(func(news *tally) { news.missed++ })
			return nil, ctx.Err()
		}
	}
}

// take returns a spare connection, or else what tells when to try again.
func (l *Listener) take() (net.Conn, <-chan struct{}) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for len(l.spare) > 0 {
		last := l.spare[len(l.spare)-1]
		l.spare = l.spare[:len(l.spare)-1]
		if isSilent(last) {
			return last, nil
		}
		last.NetConn().Close()
		l.news.dropped++
	}
	return nil, l.arrived
}

// isSilent reports whether nothing has happened to a spare connection. The
// phone speaks only when it is spoken to, so anything else is a goodbye.
func isSilent(conn *tls.Conn) bool {
	raw, err := conn.NetConn().(*net.TCPConn).SyscallConn()
	if err != nil {
		return false
	}
	var peeked error
	err = raw.Control(func(fd uintptr) {
		_, _, peeked = unix.Recvfrom(int(fd), make([]byte, 1), unix.MSG_PEEK|unix.MSG_DONTWAIT)
	})
	return err == nil && peeked == unix.EAGAIN
}
