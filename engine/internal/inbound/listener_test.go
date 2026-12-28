package inbound

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"hiddenlink/engine/internal/fakephone"
)

var secret = bytes.Repeat([]byte("s"), 32)

func listen(t *testing.T, port uint16) (*Listener, fakephone.Tablet) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pkcs8, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	identity, err := Identity(pkcs8)
	if err != nil {
		t.Fatal(err)
	}
	l, err := Listen(Config{Port: port, TLS: identity, Secret: secret, Log: func(string, string, ...any) {}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.Close)
	return l, fakephone.Tablet{
		Addr: fmt.Sprintf("127.0.0.1:%d", l.Port()), Pin: fakephone.Pin(&key.PublicKey), Secret: secret,
	}
}

// connect makes a spare connection and waits until the listener has it.
func connect(t *testing.T, l *Listener, tablet fakephone.Tablet) *tls.Conn {
	t.Helper()
	before := l.spares()
	conn, err := fakephone.Greet(t.Context(), tablet)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	eventually(t, "the connection is there", func() bool { return l.spares() > before || before == maxSpare })
	return conn
}

func (l *Listener) spares() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.spare)
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for range 500 {
		if ok() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("%s: not within 5 s", what)
}

// expectPair checks that what goes into one end comes out of the other.
func expectPair(t *testing.T, near net.Conn, far net.Conn) {
	t.Helper()
	near.SetDeadline(time.Now().Add(5 * time.Second))
	far.SetDeadline(time.Now().Add(5 * time.Second))
	for _, c := range []struct{ from, to net.Conn }{{near, far}, {far, near}} {
		want := make([]byte, 100_000)
		rand.Read(want)
		go c.from.Write(want)
		got := make([]byte, len(want))
		if _, err := io.ReadFull(c.to, got); err != nil || !bytes.Equal(got, want) {
			t.Fatalf("the data did not arrive: %v", err)
		}
	}
}

func dial(t *testing.T, l *Listener) net.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	conn, err := l.DialContext(ctx, "tcp4", "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn
}

func TestNewestFirst(t *testing.T) {
	l, tablet := listen(t, 0)
	first, second := connect(t, l, tablet), connect(t, l, tablet)
	expectPair(t, dial(t, l), second)
	expectPair(t, dial(t, l), first)
}

func TestWaitsForThePhone(t *testing.T) {
	l, tablet := listen(t, 0)
	ctx, cancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer cancel()
	if _, err := l.DialContext(ctx, "tcp4", ""); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("without a phone: %v", err)
	}
	const waiting = 10
	conns := make(chan net.Conn, waiting)
	for range waiting {
		go func() { conns <- dial(t, l) }()
	}
	time.Sleep(50 * time.Millisecond)
	for range waiting {
		conn, err := fakephone.Greet(t.Context(), tablet)
		if err != nil {
			t.Fatal(err)
		}
		expectPair(t, <-conns, conn)
	}
}

func TestDeadConnectionsAreNotHandedOut(t *testing.T) {
	l, tablet := listen(t, 0)
	alive := connect(t, l, tablet)
	connect(t, l, tablet).Close()
	connect(t, l, tablet).NetConn().(*net.TCPConn).Close() // without a word
	talkative := connect(t, l, tablet)
	talkative.Write([]byte("hello?")) // the phone is not supposed to speak first
	time.Sleep(100 * time.Millisecond)
	expectPair(t, dial(t, l), alive)
}

func TestStrangers(t *testing.T) {
	l, tablet := listen(t, 0)
	for name, send := range map[string][]byte{
		"wrong secret":    append([]byte{helloVersion}, bytes.Repeat([]byte("S"), 32)...),
		"another version": append([]byte{helloVersion + 1}, secret...),
		"a web request":   []byte("GET / HTTP/1.1\r\nHost: tablet.local\r\n\r\n"),
	} {
		conn, err := tls.Dial("tcp", tablet.Addr, &tls.Config{InsecureSkipVerify: true})
		if err != nil {
			t.Fatal(err)
		}
		conn.Write(send)
		conn.SetDeadline(time.Now().Add(5 * time.Second))
		if n, err := conn.Read(make([]byte, 1)); n != 0 || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("%s: %v", name, err)
		}
		conn.Close()
	}
	if conn, err := tls.Dial("tcp", tablet.Addr, &tls.Config{InsecureSkipVerify: true, MaxVersion: tls.VersionTLS12}); err == nil {
		conn.Close()
		t.Error("accepted an old version of TLS")
	}
	plain, err := net.Dial("tcp", tablet.Addr)
	if err != nil {
		t.Fatal(err)
	}
	defer plain.Close()
	plain.Write(append([]byte{helloVersion}, secret...))
	if l.spares() != 0 {
		t.Error("took a stranger for the phone")
	}
	phone := connect(t, l, tablet)
	expectPair(t, dial(t, l), phone)

	other := tablet
	other.Pin[0]++
	if conn, err := fakephone.Greet(t.Context(), other); err == nil {
		conn.Close()
		t.Error("the phone took another tablet for its own")
	}
}

func TestLimits(t *testing.T) {
	l, tablet := listen(t, 0)
	oldest := connect(t, l, tablet)
	for range maxSpare {
		connect(t, l, tablet)
	}
	if n := l.spares(); n != maxSpare {
		t.Errorf("%d spare connections, want %d", n, maxSpare)
	}
	oldest.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := oldest.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("the oldest one: %v", err)
	}

	// Strangers who say nothing cannot take up more than their share.
	var silent []net.Conn
	for range maxGreeting + 8 {
		conn, err := net.Dial("tcp", tablet.Addr)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		silent = append(silent, conn)
	}
	first := silent[0]
	first.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := first.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("one too many: %v", err)
	}
	// The phone comes in all the same.
	dial(t, l)
	phone := connect(t, l, tablet)
	expectPair(t, dial(t, l), phone)
}

func TestClose(t *testing.T) {
	l, tablet := listen(t, 0)
	conn := connect(t, l, tablet)
	used := dial(t, l)
	spare := connect(t, l, tablet)
	waiting := make(chan error)
	l.Close()
	go func() {
		_, err := l.DialContext(t.Context(), "tcp4", "")
		waiting <- err
	}()
	if err := <-waiting; !errors.Is(err, net.ErrClosed) {
		t.Errorf("after the end: %v", err)
	}
	spare.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := spare.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("a spare connection after the end: %v", err)
	}
	expectPair(t, used, conn) // not our business any more
	if conn, err := fakephone.Greet(t.Context(), tablet); err == nil {
		conn.Close()
		t.Error("still listening")
	}
	l.Close()
}

func TestTally(t *testing.T) {
	l, tablet := listen(t, 0)
	tally := func() string {
		l.mu.Lock()
		defer l.mu.Unlock()
		return l.news.String()
	}
	if got := tally(); got != "" {
		t.Errorf("at first: %q", got)
	}
	connect(t, l, tablet).Close()
	connect(t, l, tablet)
	connect(t, l, tablet).Close()
	time.Sleep(100 * time.Millisecond)
	dial(t, l)
	ctx, cancel := context.WithTimeout(t.Context(), 50*time.Millisecond)
	defer cancel()
	l.DialContext(ctx, "tcp4", "")
	stranger := tablet
	stranger.Secret = bytes.Repeat([]byte("S"), 32)
	conn, err := fakephone.Greet(t.Context(), stranger)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.Read(make([]byte, 1))
	want := ", 3 new, 1 used, 2 dropped, 1 missed, 1 refused (it does not know the secret), longest wait 0 ms"
	eventually(t, "everything is counted", func() bool { return tally() == want })

	stranger.Pin[0]++
	fakephone.Greet(t.Context(), stranger)
	eventually(t, "the phone has refused us", func() bool {
		return strings.Contains(tally(), "2 refused (remote error: tls: ")
	})
	plain, err := net.Dial("tcp", tablet.Addr)
	if err != nil {
		t.Fatal(err)
	}
	plain.(*net.TCPConn).SetLinger(0)
	plain.Close()
	eventually(t, "the end is described without addresses", func() bool {
		return strings.Contains(tally(), "3 refused (read: connection reset by peer)")
	})
}

func TestReport(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		lines := make(chan string, 10)
		l := &Listener{done: make(chan struct{}), config: Config{Log: func(level, format string, args ...any) {
			lines <- level + ": " + fmt.Sprintf(format, args...)
		}}}
		go l.report()
		l.note(func(news *tally) { news.used, news.wait = 3, 1234*time.Millisecond })
		time.Sleep(3 * logInterval)
		close(l.done)
		synctest.Wait()
		if n := len(lines); n != 1 {
			t.Fatalf("%d lines, want one as long as nothing changes", n)
		}
		want := "info: connections from the phone: 0 spare, 3 used, longest wait 1234 ms"
		if got := <-lines; got != want {
			t.Errorf("got  %q\nwant %q", got, want)
		}
	})
}

func TestCloseWhileSomebodyWaits(t *testing.T) {
	l, _ := listen(t, 0)
	waiting := make(chan error)
	go func() {
		_, err := l.DialContext(t.Context(), "tcp4", "")
		waiting <- err
	}()
	time.Sleep(50 * time.Millisecond)
	l.Close()
	if err := <-waiting; !errors.Is(err, net.ErrClosed) {
		t.Errorf("got %v", err)
	}
}

func TestPort(t *testing.T) {
	first, _ := listen(t, 0)
	second, tablet := listen(t, first.Port())
	if second.Port() == first.Port() {
		t.Fatal("two listeners on one port")
	}
	phone := connect(t, second, tablet)
	expectPair(t, dial(t, second), phone)
	first.Close()
	if again, _ := listen(t, first.Port()); again.Port() != first.Port() {
		t.Errorf("port %d instead of %d, which is free again", again.Port(), first.Port())
	}
}

func TestNeighbors(t *testing.T) {
	for addr, want := range map[string]bool{
		"fe80::1%eth0": true, "::1": true, "127.0.0.1": true, "::ffff:127.0.0.1": true, "169.254.3.4": true,
		"2001:db8::1": false, "fd00::1": false, "192.168.0.5": false, "::ffff:192.168.0.5": false, "10.0.0.1": false,
	} {
		if got := isNeighbor(netip.MustParseAddr(addr)); got != want {
			t.Errorf("%s: %v", addr, got)
		}
	}
}

func TestIdentity(t *testing.T) {
	if _, err := Identity([]byte("nonsense")); err == nil {
		t.Error("accepted nonsense")
	}
}

func TestOnlyStreams(t *testing.T) {
	l, tablet := listen(t, 0)
	connect(t, l, tablet)
	if _, err := l.DialContext(t.Context(), "udp4", ""); !errors.Is(err, errors.ErrUnsupported) {
		t.Errorf("a socket for datagrams: %v", err)
	}
}
