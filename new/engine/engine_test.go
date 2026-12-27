package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/fakephone"
	"hiddenlink/engine/internal/faketablet"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

const (
	runEngine = "HL_TEST_RUN_ENGINE"
	code      = "481516"
)

// TestMain lets the tests start their own executable as the engine.
func TestMain(m *testing.M) {
	if os.Getenv(runEngine) != "" {
		main()
		return
	}
	os.Exit(m.Run())
}

// app plays the Android app. It runs the engine and talks to it.
type app struct {
	*testing.T
	engine *exec.Cmd
	conn   *net.UnixConn
	states chan stateMessage
	exited chan struct{}

	mu     sync.Mutex
	output bytes.Buffer // everything that the engine has ever said
	errors bytes.Buffer
	stats  statsMessage
	logs   []logMessage
}

var apps atomic.Int64

func startApp(t *testing.T) *app {
	t.Helper()
	name := fmt.Sprintf("hl-app-%d-%d", os.Getpid(), apps.Add(1))
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: "@" + name, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()

	a := &app{T: t, states: make(chan stateMessage, 100), exited: make(chan struct{})}
	a.engine = exec.Command(os.Args[0], "-sock", name)
	a.engine.Env = append(os.Environ(), runEngine+"=1")
	a.engine.Stderr = &a.errors
	if err := a.engine.Start(); err != nil {
		t.Fatal(err)
	}
	go func() {
		a.engine.Wait()
		close(a.exited)
	}()
	t.Cleanup(func() {
		a.engine.Process.Kill()
		<-a.exited
	})

	l.SetDeadline(time.Now().Add(10 * time.Second))
	if a.conn, err = l.AcceptUnix(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { a.conn.Close() })
	lines := bufio.NewReader(a.conn)
	if first, err := lines.ReadString('\n'); first != `{"t":"hello","version":"1"}`+"\n" {
		t.Fatalf("the engine began with %q, %v", first, err)
	}
	go a.read(lines)
	return a
}

func (a *app) read(lines *bufio.Reader) {
	defer close(a.states)
	for {
		line, err := lines.ReadBytes('\n')
		if err != nil {
			return
		}
		a.mu.Lock()
		a.output.Write(line)
		var kind struct{ T string }
		json.Unmarshal(line, &kind)
		switch kind.T {
		case "state":
			var s stateMessage
			json.Unmarshal(line, &s)
			a.states <- s
		case "stats":
			json.Unmarshal(line, &a.stats)
		case "log":
			var l logMessage
			json.Unmarshal(line, &l)
			a.logs = append(a.logs, l)
		default:
			a.Errorf("unknown message %s", line)
		}
		a.mu.Unlock()
	}
}

func (a *app) send(line string, fds ...int) {
	a.Helper()
	if _, _, err := a.conn.WriteMsgUnix([]byte(line+"\n"), unix.UnixRights(fds...), nil); err != nil {
		a.Fatal(err)
	}
}

func (a *app) configure(port uint16, pass string) {
	a.Helper()
	a.send(fmt.Sprintf(`{"t":"config","port":%d,"user":"tab","pass":%q,"dns":["1.1.1.1","8.8.8.8"],"dns_ip":"172.19.0.2","addr":""}`, port, pass))
}

// expect waits for the next state and checks it. Hints during a search depend on
// its timing, so they do not count.
func (a *app) expect(want link.State) stateMessage {
	a.Helper()
	timeout := time.After(15 * time.Second)
	for {
		select {
		case s := <-a.states:
			if s.State == link.Searching && s.Msg != "" {
				continue
			}
			if s.State != want {
				a.Fatalf("the state is %+v, want %s", s, want)
			}
			return s
		case <-timeout:
			a.Fatalf("no news, want %s", want)
		}
	}
}

// expectExit waits for the end of the engine, which must be a quiet one. After
// that, output is complete.
func (a *app) expectExit() {
	a.Helper()
	select {
	case <-a.exited:
	case <-time.After(5 * time.Second):
		a.Fatal("the engine is still running")
	}
	if status := a.engine.ProcessState.ExitCode(); status != 0 || a.errors.Len() > 0 {
		a.Errorf("exit status %d\n%s", status, &a.errors)
	}
	for range a.states { // until everything has been read
	}
}

func (a *app) hasLogged(part string) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, l := range a.logs {
		if strings.Contains(l.Msg, part) {
			return true
		}
	}
	return false
}

// connect hands a new tun device to the engine and returns the tablet at its
// other end.
func (a *app) connect() *faketablet.Tablet {
	a.Helper()
	tablet, tun, err := faketablet.New(8500)
	if err != nil {
		a.Fatal(err)
	}
	a.Cleanup(tablet.Close)
	a.send(`{"t":"tun","mtu":8500}`, tun)
	unix.Close(tun)
	return tablet
}

// The network of the tablet is a part of the loopback network.
const (
	ownNet    = `{"t":"nets","nets":[{"name":"swlan0","addr":"127.0.49.1","prefix":24}]}`
	phoneAddr = "127.0.49.50"
)

type phone struct {
	*fakephone.Phone
	*testing.T
	listener net.Listener
	addr     string

	mu    sync.Mutex
	conns []net.Conn
}

func startPhone(t *testing.T) *phone {
	p := &phone{Phone: &fakephone.Phone{Dial: dialInternet}, T: t}
	p.SetCode(code)
	p.SetListenPacket(fakephone.ListenInternet)
	p.addr = phoneAddr + ":0"
	p.start()
	t.Cleanup(p.stop)
	return p
}

func (p *phone) start() {
	p.Helper()
	l, err := net.Listen("tcp4", p.addr)
	if err != nil {
		p.Fatal(err)
	}
	p.listener, p.addr = l, l.Addr().String()
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			p.mu.Lock()
			p.conns = append(p.conns, conn)
			p.mu.Unlock()
			go p.ServeConn(conn)
		}
	}()
}

// stop makes the phone vanish together with all its connections.
func (p *phone) stop() {
	p.listener.Close()
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, conn := range p.conns {
		conn.Close()
	}
	p.conns = nil
}

func (p *phone) port() uint16 { return netip.MustParseAddrPort(p.addr).Port() }

// dialInternet reaches a resolver on port 53, an echo service on port 7, and
// nothing else.
func dialInternet(target netip.AddrPort) (net.Conn, error) {
	near, far := net.Pipe()
	switch target.Port() {
	case 53:
		go fakephone.ServeDNS(far)
	case 7:
		go io.Copy(far, far)
	default:
		return nil, fakephone.Refusal(5)
	}
	return near, nil
}

var (
	echo      = netip.MustParseAddrPort("192.0.2.1:7")
	closed    = netip.MustParseAddrPort("192.0.2.1:81")
	tabletDNS = netip.MustParseAddrPort("172.19.0.2:53")
)

func expectEcho(t *testing.T, conn net.Conn, text string) {
	t.Helper()
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.WriteString(conn, text); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(text))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != text {
		t.Fatalf("got %q, %v", got, err)
	}
}

func expectTCP(t *testing.T, tablet *faketablet.Tablet) net.Conn {
	t.Helper()
	conn, err := tablet.DialTCP(t.Context(), echo)
	if err != nil {
		t.Fatal(err)
	}
	expectEcho(t, conn, "hello through TCP")
	return conn
}

func expectUDP(t *testing.T, tablet *faketablet.Tablet) {
	t.Helper()
	conn, err := tablet.DialUDP(echo)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	expectEcho(t, conn, "hello through UDP")
}

func expectDNS(t *testing.T, tablet *faketablet.Tablet) {
	t.Helper()
	conn, err := tablet.DialUDP(tabletDNS)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	query := dns.Query("secret-name.example")
	conn.Write(query)
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	answer := make([]byte, 1000)
	if n, err := conn.Read(answer); err != nil || !bytes.Equal(answer[:n], fakephone.Answer(query)) {
		t.Fatalf("got %q, %v", answer[:n], err)
	}
}

// eventually returns the time it took.
func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !ok(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("%s: not within 10 s", what)
		}
	}
}

// The life of an engine: pairing, traffic, a phone that goes away and comes
// back, another VPN, and the end.
func TestEngine(t *testing.T) {
	phone := startPhone(t)
	app := startApp(t)
	if s := app.expect(link.Idle); s != (stateMessage{T: "state", State: link.Idle, UDP: socks.UDPNone}) {
		t.Errorf("the first state is %+v", s)
	}

	app.configure(phone.port(), "")
	app.send(ownNet)
	app.expect(link.Searching)
	if s := app.expect(link.AuthFailed); s.Addr != phone.addr {
		t.Errorf("a server without a code: %+v", s)
	}
	app.configure(phone.port(), "000000")
	app.expect(link.Searching)
	app.expect(link.AuthFailed)
	app.configure(phone.port(), code)
	app.expect(link.Searching)
	if s := app.expect(link.Up); s.Addr != phone.addr || s.UDP != socks.UDPNone || s.RTT < 1 {
		t.Errorf("up at first: %+v", s)
	}
	if s := app.expect(link.Up); s.UDP != socks.UDPOverTCP {
		t.Errorf("up with UDP: %+v", s)
	}

	first := app.connect()
	conn := expectTCP(t, first)
	expectUDP(t, first)
	expectDNS(t, first)
	if _, err := first.DialTCP(t.Context(), closed); err == nil || !strings.Contains(err.Error(), "refused") {
		t.Errorf("a closed port: %v", err)
	}
	eventually(t, "the statistics arrive", func() bool {
		app.mu.Lock()
		defer app.mu.Unlock()
		return app.stats.TCP == 1 && app.stats.UDP == 1 && app.stats.Up >= 34 && app.stats.Down >= 34
	})

	phone.stop()
	if _, err := conn.Read(make([]byte, 1)); err == nil {
		t.Error("read something from a dead connection")
	}
	first.DialTCP(t.Context(), echo) // fails, and makes the engine look after the phone
	app.expect(link.Searching)
	phone.start()
	app.expect(link.Up)
	app.expect(link.Up) // with UDP again
	expectTCP(t, first).Close()

	second := app.connect()
	expectTCP(t, second).Close()
	expectUDP(t, second)
	expectDNS(t, second)
	app.send(`{"t":"untun"}`)
	app.send(`{"t":"nets","nets":[]}`)
	app.expect(link.Idle)

	app.send(`{"t":"quit"}`)
	app.expectExit()
	for _, secret := range []string{code, "000000", "secret-name", echo.Addr().String()} {
		if strings.Contains(app.output.String(), secret) {
			t.Errorf("the engine mentioned %q:\n%s", secret, &app.output)
		}
	}
}

func TestExitWithApp(t *testing.T) {
	app := startApp(t)
	app.connect()
	app.conn.Close()
	app.expectExit()
}

func TestWithoutApp(t *testing.T) {
	engine := exec.Command(os.Args[0], "-sock", "hl-nobody-listens-here")
	engine.Env = append(os.Environ(), runEngine+"=1")
	out, err := engine.CombinedOutput()
	if engine.ProcessState.ExitCode() != 1 || !strings.Contains(string(out), "connection refused") {
		t.Errorf("got %q, %v", out, err)
	}
}

func TestStrangeMessages(t *testing.T) {
	phone := startPhone(t)
	app := startApp(t)
	app.expect(link.Idle)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	noTun := int(w.Fd())

	for _, c := range []struct {
		line string
		log  string
		fds  []int
	}{
		{line: `{"t":"config","pass":481516}`, log: "malformed"},
		{line: `garbage`, log: "malformed"},
		{line: `{"t":"config","pass":"` + strings.Repeat("7", 256) + `"}`, log: "too long"},
		{line: `{"t":"config","dns":["dns.example"]}`, log: `ignored DNS server "dns.example"`},
		{line: `{"t":"config","addr":"phone.example"}`, log: `ignored "phone.example"`},
		{line: `{"t":"nets","nets":[{"addr":"fe80::1","prefix":64}]}`, log: "ignored network fe80::1/64"},
		{line: `{"t":"nets","nets":[{"addr":"127.0.49.1","prefix":33}]}`, log: "ignored network 127.0.49.1/33"},
		{line: `{"t":"tun","mtu":8500}`, log: "no file descriptor"},
		{line: `{"t":"tun"}`, log: "MTU", fds: []int{noTun}},
		{line: `{"t":"tun","mtu":8500}`, log: "the tun device stopped working", fds: []int{noTun}},
	} {
		app.send(c.line, c.fds...)
		eventually(t, c.log, func() bool { return app.hasLogged(c.log) })
	}
	app.send(`{"t":"untun"}`)
	w.Close()
	r.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := r.Read(make([]byte, 1)); err != io.EOF {
		t.Errorf("the engine kept a descriptor: %v", err)
	}

	// None of this keeps it from working. An address without a port is enough.
	app.send(`{"t":"something new"}` + "\n" + `{}`)
	app.send(fmt.Sprintf(`{"t":"config","port":%d,"pass":%q,"dns":["1.1.1.1"],"addr":%q,"extra":{}}`, phone.port(), code, phoneAddr))
	app.expect(link.Searching)
	app.expect(link.Up)
	app.send(`{"t":"quit"}`)
	app.expectExit()
	if strings.Contains(app.output.String(), code) || strings.Contains(app.output.String(), "777") {
		t.Errorf("the engine gave a code away:\n%s", &app.output)
	}
}

func TestParseFixed(t *testing.T) {
	for in, want := range map[string]string{
		"192.168.49.50:1080": "192.168.49.50:1080",
		"192.168.49.50":      "192.168.49.50:7890",
		"[fe80::1]:1080":     "",
		"fe80::1":            "",
		"phone:1080":         "",
	} {
		got := parseFixed(in, 7890)
		if got.IsValid() != (want != "") || got.IsValid() && got.String() != want {
			t.Errorf("%s: %v", in, got)
		}
	}
}

// An app that does not listen must neither stop the engine nor miss the last
// state when it comes back.
func TestSlowApp(t *testing.T) {
	o := newOutbox(nil, nil)
	for i := range 100 {
		o.state(link.Status{State: link.Up, RTT: time.Duration(i) * time.Millisecond})
		o.log("info", "line %d", i)
	}
	if len(o.logs) != maxLogs {
		t.Errorf("%d logs in a row, want %d", len(o.logs), maxLogs)
	}
	var last stateMessage
	for len(o.states) > 0 {
		last = <-o.states
	}
	if last.RTT != 99 {
		t.Errorf("the last state is %+v", last)
	}
}

func TestUploadsDoNotHideInTheSendBuffer(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	conn, err := newDialer().Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	raw, err := conn.(*net.TCPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	raw.Control(func(fd uintptr) {
		limit, err := unix.GetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NOTSENT_LOWAT)
		if err != nil || limit != unsentLimit {
			t.Errorf("the limit is %d (%v), want %d", limit, err, unsentLimit)
		}
	})
}
