package inbound

import (
	"bytes"
	"context"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"

	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

// startPhone runs the program that HL_PHONE names, with its arguments. In them,
// {tablet} stands for the text of the QR code and {port} for our port. A phone
// that does not want to know the port finds the tablet by its name.
func startPhone(t *testing.T, tablet fakephone.Tablet, port uint16) {
	t.Helper()
	command := os.Getenv("HL_PHONE")
	if command == "" {
		t.Skip("HL_PHONE does not say how to start the phone")
	}
	if !strings.Contains(command, "{port}") {
		announce(t, port)
	}
	values := strings.NewReplacer("{tablet}", tablet.Code(), "{port}", fmt.Sprint(port))
	start(t, strings.Fields(values.Replace(command)))
}

// announce gives the tablet a name that nobody has seen before, as the app does.
func announce(t *testing.T, port uint16) (withdraw func()) {
	t.Helper()
	name := "tab" + rand.Text()[:8]
	return start(t, []string{"dns-sd", "-P", name, "_hiddenlink-tab._tcp", "local", fmt.Sprint(port), name + ".local", "127.0.0.1"})
}

func start(t *testing.T, command []string) (stop func()) {
	t.Helper()
	var out bytes.Buffer
	program := exec.Command(command[0], command[1:]...)
	program.Stdout, program.Stderr = &out, &out
	if err := program.Start(); err != nil {
		t.Fatal(err)
	}
	stop = sync.OnceFunc(func() {
		program.Process.Kill()
		program.Wait()
		if t.Failed() {
			t.Logf("%s said:\n%s", command[0], &out)
		}
	})
	t.Cleanup(stop)
	return stop
}

// services is an internet on this computer, where phones refuse to go to 127.0.0.1.
type services struct{ resolver, echo, reset netip.AddrPort }

func startServices(t *testing.T) services {
	t.Helper()
	probe, err := net.Dial("udp4", "192.0.2.1:9")
	if err != nil {
		t.Fatal(err)
	}
	host := probe.LocalAddr().(*net.UDPAddr).IP.String()
	probe.Close()
	listen := func(serve func(net.Conn)) netip.AddrPort {
		l, err := net.Listen("tcp4", host+":0")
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
				go serve(conn)
			}
		}()
		return netip.MustParseAddrPort(l.Addr().String())
	}
	answer := func(at netip.AddrPort, answer func([]byte) []byte) {
		socket, err := net.ListenPacket("udp4", at.String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { socket.Close() })
		go func() {
			b := make([]byte, 64<<10)
			for {
				n, from, err := socket.ReadFrom(b)
				if err != nil {
					return
				}
				socket.WriteTo(answer(b[:n]), from)
			}
		}()
	}
	s := services{
		resolver: listen(fakephone.ServeDNS),
		echo:     listen(func(c net.Conn) { io.Copy(c, c); c.Close() }),
		reset: listen(func(c net.Conn) {
			io.WriteString(c, "not everything")
			io.ReadFull(c, make([]byte, 1))
			c.(*net.TCPConn).SetLinger(0)
			c.Close()
		}),
	}
	answer(s.resolver, fakephone.Answer)
	answer(s.echo, bytes.Clone)
	return s
}

// TestRealPhone checks that a phone which somebody else has written fits to what
// the engine does with its connections.
func TestRealPhone(t *testing.T) {
	first, tablet := listen(t, 0)
	startPhone(t, tablet, first.Port())
	internet := startServices(t)

	statuses := make(chan link.Status, 100)
	manager := link.NewManager(link.Options{
		Received: func() uint64 { return 0 },
		Uploaded: func() uint64 { return 0 },
		Report:   func(s link.Status) { statuses <- s },
		Log:      func(level, format string, args ...any) { t.Logf(level+": "+format, args...) },
	})
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		manager.Run(ctx)
		close(done)
	}()
	defer func() { cancel(); <-done }()

	config := link.Config{User: "tab", Resolvers: []netip.AddrPort{internet.resolver}, Inbound: first}
	manager.Configure(config)
	path := expectUp(t, manager, statuses)
	t.Run("streams", func(t *testing.T) { testStreams(t, path.Server, internet) })
	t.Run("many at once", func(t *testing.T) { testManyAtOnce(t, path.Server, internet.echo) })
	t.Run("datagrams", func(t *testing.T) { testDatagrams(t, path.Server, internet) })

	// The app of the tablet has started the engine again, and the port was taken.
	first.Close()
	second, err := Listen(first.config)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	if strings.Contains(os.Getenv("HL_PHONE"), "{port}") {
		startPhone(t, tablet, second.Port())
	} else {
		announce(t, second.Port())
	}
	config.Inbound = second
	manager.Configure(config)
	path = expectUp(t, manager, statuses)
	t.Run("streams again", func(t *testing.T) { testStreams(t, path.Server, internet) })
}

func expectUp(t *testing.T, m *link.Manager, statuses <-chan link.Status) *link.Path {
	t.Helper()
	start := time.Now()
	limit := time.After(30 * time.Second)
	for {
		select {
		case s := <-statuses:
			t.Logf("%.1f s: %+v", time.Since(start).Seconds(), s)
			if s.State != link.Up || s.UDP == socks.UDPUnknown {
				continue
			}
			if s.UDP != socks.UDPOverTCP {
				t.Errorf("UDP mode %q", s.UDP)
			}
			eventually(t, "the phone takes whole handshakes", func() bool { return m.Current().Server.Pipelined() })
			return m.Current()
		case <-limit:
			t.Fatal("not up within 30 s")
		}
	}
}

func testStreams(t *testing.T, server *socks.Server, internet services) {
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	open := func(target netip.AddrPort) socks.Stream {
		t.Helper()
		stream, err := server.Connect(ctx, target)
		if err != nil {
			t.Fatal(err)
		}
		stream.SetDeadline(time.Now().Add(20 * time.Second))
		return stream
	}

	stream := open(internet.echo)
	defer stream.Close()
	want := make([]byte, 5_000_000)
	rand.Read(want)
	go func() {
		stream.Write(want)
		stream.CloseWrite()
	}()
	if got, err := io.ReadAll(stream); err != nil || !bytes.Equal(got, want) {
		t.Errorf("got %d of %d bytes and %v", len(got), len(want), err)
	}

	broken := open(internet.reset)
	defer broken.Close()
	broken.Write([]byte("x"))
	if got, err := io.ReadAll(broken); err == nil {
		t.Errorf("a connection that broke after %q looks finished", got)
	}

	closed := netip.AddrPortFrom(internet.echo.Addr(), 1)
	if _, err := server.Connect(ctx, closed); err != socks.ReplyError(5) {
		t.Errorf("a closed port: %v", err)
	}
}

func testManyAtOnce(t *testing.T, server *socks.Server, echo netip.AddrPort) {
	const count = 100
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	start := time.Now()
	failed := make(chan error, count)
	for range count {
		go func() {
			stream, err := server.Connect(ctx, echo)
			if err != nil {
				failed <- err
				return
			}
			defer stream.Close()
			stream.SetDeadline(time.Now().Add(20 * time.Second))
			io.WriteString(stream, "hello")
			stream.CloseWrite()
			got, err := io.ReadAll(stream)
			if err == nil && string(got) != "hello" {
				err = fmt.Errorf("got %q", got)
			}
			failed <- err
		}()
	}
	for range count {
		if err := <-failed; err != nil {
			t.Error(err)
		}
	}
	t.Logf("%d connections took %v", count, time.Since(start))
}

func testDatagrams(t *testing.T, server *socks.Server, internet services) {
	conn, err := server.OpenPacketConn(t.Context(), socks.UDPOverTCP, internet.echo)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	giveUp := time.AfterFunc(10*time.Second, func() { conn.Close() })
	defer giveUp.Stop()
	for _, size := range []int{1, 1200, 0, 1472} {
		want := make([]byte, size)
		rand.Read(want)
		if err := conn.Send(want, internet.echo); err != nil {
			t.Fatal(err)
		}
		got, from, err := conn.Receive()
		if err != nil || from != internet.echo || !bytes.Equal(got, want) {
			t.Fatalf("got %d bytes from %v, %v; want %d", len(got), from, err, size)
		}
	}
}
