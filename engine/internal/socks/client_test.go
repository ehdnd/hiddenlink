package socks

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"hiddenlink/engine/internal/fakephone"
)

var anywhere = netip.MustParseAddrPort("192.0.2.1:80")

// startPhone runs a phone on loopback, with an internet that echoes everything.
func startPhone(t *testing.T, code string) (*fakephone.Phone, *Server) {
	t.Helper()
	phone := &fakephone.Phone{Dial: dialEcho}
	phone.SetListenPacket(fakephone.ListenInternet)
	phone.SetCode(code)
	return phone, serve(t, phone.ServeConn, code)
}

func serve(t *testing.T, handle func(net.Conn), pass string) *Server {
	t.Helper()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go handle(conn)
		}
	}()
	addr := l.Addr().(*net.TCPAddr).AddrPort()
	return &Server{Addr: addr, User: "tab", Pass: pass, Dialer: &net.Dialer{}}
}

func dialEcho(target netip.AddrPort) (net.Conn, error) {
	if target.Port() != 80 {
		return nil, fakephone.Refusal(5)
	}
	near, far := net.Pipe()
	go func() {
		io.Copy(far, far)
		far.Close()
	}()
	return near, nil
}

func expectEcho(t *testing.T, s *Server) {
	t.Helper()
	conn, err := s.Connect(t.Context(), anywhere)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	want := []byte("hello through the phone")
	if _, err := conn.Write(want); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(want))
	if _, err := io.ReadFull(conn, got); err != nil || !bytes.Equal(got, want) {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestSequential(t *testing.T) {
	phone, s := startPhone(t, "123456")
	if err := s.Login(t.Context(), time.Second); err != nil {
		t.Fatal(err)
	}
	expectEcho(t, s)
	if phone.Pipelined.Load() != 0 {
		t.Error("the handshake was pipelined without being asked to")
	}
}

func TestPipelined(t *testing.T) {
	for _, code := range []string{"123456", ""} {
		phone, s := startPhone(t, code)
		if err := s.Login(t.Context(), time.Second); err != nil {
			t.Fatal(err)
		}
		expectEcho(t, s.Pipelining())
		if s.Pipelined() {
			t.Error("a trial changed the server itself")
		}
		s.SetPipelined()
		expectEcho(t, s)
		if n := phone.Pipelined.Load(); n != 2 {
			t.Errorf("code %q: %d handshakes arrived in one piece, want 2", code, n)
		}
	}
}

func TestPipeliningIsGivenUpWhenItFails(t *testing.T) {
	phone, s := startPhone(t, "123456")
	phone.NoPipelining = true
	if err := s.Login(t.Context(), time.Second); err != nil {
		t.Fatal(err)
	}
	s.SetPipelined()
	if conn, err := s.Connect(t.Context(), anywhere); err == nil {
		conn.Close()
		t.Fatal("a server that forgets pipelined bytes answered")
	}
	if s.Pipelined() {
		t.Fatal("still pipelining")
	}
	expectEcho(t, s)
}

func TestNoAuthentication(t *testing.T) {
	_, s := startPhone(t, "")
	s.Pass = "123456"
	if err := s.Login(t.Context(), time.Second); err != nil {
		t.Fatal(err)
	}
	s.Pass = ""
	expectEcho(t, s)
}

func TestRejected(t *testing.T) {
	phone, s := startPhone(t, "123456")
	s.Pass = "654321"
	if err := s.Login(t.Context(), time.Second); err != ErrAuth {
		t.Errorf("wrong code: %v", err)
	}
	if _, err := s.Connect(t.Context(), anywhere); err != ErrAuth {
		t.Errorf("wrong code: %v", err)
	}
	if n := phone.Rejected.Load(); n != 2 {
		t.Errorf("%d attempts, want 2", n)
	}
	s.Pass = ""
	if err := s.Login(t.Context(), time.Second); err != ErrAuth {
		t.Errorf("no code: %v", err)
	}
	if n := phone.Rejected.Load(); n != 2 {
		t.Error("tried to log in without a code")
	}
}

func TestRefusedDestination(t *testing.T) {
	_, s := startPhone(t, "123456")
	_, err := s.Connect(t.Context(), netip.MustParseAddrPort("192.0.2.1:81"))
	if err != ReplyError(5) {
		t.Fatalf("got %v", err)
	}
}

func TestStrangeServers(t *testing.T) {
	answer := func(s string) func(net.Conn) {
		return func(conn net.Conn) {
			io.ReadAtLeast(conn, make([]byte, 10), 1)
			io.WriteString(conn, s)
			conn.Close()
		}
	}
	for _, test := range []struct {
		name   string
		answer string
		want   error
	}{
		{"web server", "HTTP/1.1 400 Bad Request\r\n\r\n", ErrProtocol},
		{"SOCKS4", "\x00\x5b", ErrProtocol},
		{"unknown method", "\x05\x01", ErrProtocol},
		{"no acceptable method", "\x05\xff", ErrAuth},
		{"closes at once", "", ErrClosed},
		{"half an answer", "\x05", io.EOF},
		{"closes instead of checking the code", "\x05\x02", ErrBlocked},
	} {
		s := serve(t, answer(test.answer), "123456")
		err := s.Login(t.Context(), time.Second)
		reset := errors.Is(err, syscall.ECONNRESET) && test.want == io.EOF
		if !errors.Is(err, test.want) && !reset {
			t.Errorf("%s: %v, want %v", test.name, err, test.want)
		}
	}
}

func TestSilentServer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		network := &fakephone.Net{}
		network.Listen("192.168.49.9:7890", func(conn net.Conn) { io.Copy(io.Discard, conn) })
		s := &Server{Addr: netip.MustParseAddrPort("192.168.49.9:7890"), User: "tab", Dialer: network}
		start := time.Now()
		if err := s.Login(t.Context(), time.Second); err != ErrNoAnswer {
			t.Errorf("got %v", err)
		}
		if d := time.Since(start); d != loginTimeout {
			t.Errorf("gave up after %v", d)
		}
	})
}

func TestAbsentServer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s := &Server{Addr: netip.MustParseAddrPort("192.168.49.9:7890"), Dialer: &fakephone.Net{}}
		start := time.Now()
		if err := s.Login(t.Context(), 700*time.Millisecond); err == nil {
			t.Error("no error")
		}
		if d := time.Since(start); d != 700*time.Millisecond {
			t.Errorf("gave up after %v", d)
		}
	})
}

// The first bytes of the destination can arrive together with the reply.
func TestDataRightAfterTheReply(t *testing.T) {
	s := serve(t, func(conn net.Conn) {
		defer conn.Close()
		io.ReadFull(conn, make([]byte, 4))
		conn.Write([]byte{5, 0})
		io.ReadFull(conn, make([]byte, 10))
		conn.Write([]byte("\x05\x00\x00\x03\x04host\x00\x50" + "greetings"))
	}, "")
	conn, err := s.Connect(t.Context(), anywhere)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if got, err := io.ReadAll(conn); string(got) != "greetings" || err != nil {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestCancel(t *testing.T) {
	stages := map[string]string{
		"greeting": "",
		"login":    "\x05\x02",
		"reply":    "\x05\x02\x01\x00",
	}
	for name, answers := range stages {
		closed := make(chan struct{})
		s := serve(t, func(conn net.Conn) {
			io.WriteString(conn, answers)
			io.Copy(io.Discard, conn)
			conn.Close()
			close(closed)
		}, "123456")
		var failed atomic.Int64
		s.Failed = func(error) { failed.Add(1) }

		ctx, cancel := context.WithCancel(t.Context())
		time.AfterFunc(50*time.Millisecond, cancel)
		if _, err := s.Connect(ctx, anywhere); err == nil {
			t.Errorf("%s: connected", name)
		}
		<-closed
		if failed.Load() != 0 {
			t.Errorf("%s: cancelling counts as a failure of the server", name)
		}
	}
}

func TestFailedHook(t *testing.T) {
	phone, s := startPhone(t, "123456")
	var failures []error
	s.Failed = func(err error) { failures = append(failures, err) }

	expectEcho(t, s)
	s.Connect(t.Context(), netip.MustParseAddrPort("192.0.2.1:81"))
	if len(failures) != 0 {
		t.Fatalf("a refused destination is not a failure of the server: %v", failures)
	}
	phone.SetOffline(true)
	s.Connect(t.Context(), anywhere)
	phone.SetCode("654321")
	s.Connect(t.Context(), anywhere)
	s.Addr = netip.AddrPortFrom(s.Addr.Addr(), 1)
	s.Connect(t.Context(), anywhere)
	if len(failures) != 3 || failures[0] != NetworkUnreachable || failures[1] != ErrAuth ||
		!errors.Is(failures[2], syscall.ECONNREFUSED) {
		t.Fatalf("got %v", failures)
	}
}

// The bytes on the wire, as RFC 1928 and RFC 1929 want them.
func TestWireFormat(t *testing.T) {
	want := "\x05\x01\x02" + "\x01\x03tab\x06123456" + "\x05\x01\x00\x01\xc0\x00\x02\x01\x00\x50"
	got := make(chan string, 1)
	s := serve(t, func(conn net.Conn) {
		b := make([]byte, 100)
		n, _ := conn.Read(b)
		got <- string(b[:n])
		conn.Close()
	}, "123456")
	s.method.Store(methodPassword)
	s.SetPipelined()
	s.Connect(t.Context(), anywhere)
	if g := <-got; g != want {
		t.Fatalf("sent %q\nwant %q", g, want)
	}
}
