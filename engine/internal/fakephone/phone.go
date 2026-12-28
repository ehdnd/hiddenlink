// Package fakephone plays the iPhone side in tests: an HL-SOCKS server written
// from the contract, an in-memory network to run it on, and small stand-ins for
// the internet behind it. With other settings it plays third-party proxies.
package fakephone

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"
)

// Refusal is an error of Dial that the phone passes on as this reply code.
type Refusal byte

func (Refusal) Error() string { return "refused by the fake internet" }

// Phone must not be copied. Fields are set before the first connection; what
// changes later has a method.
type Phone struct {
	// Dial connects to a TCP destination on the internet.
	Dial         func(target netip.AddrPort) (net.Conn, error)
	Associate    bool // offer UDP ASSOCIATE
	NoPipelining bool // like a proxy that expects one message per read

	Logins    atomic.Int64 // accepted credentials
	Rejected  atomic.Int64 // refused credentials
	Requests  atomic.Int64
	Pipelined atomic.Int64 // requests that arrived together with the greeting
	Streams   atomic.Int64 // UoT streams and associations opened so far
	Open      atomic.Int64 // connections being served now
	Spare     atomic.Int64 // connections that wait until the tablet uses them

	mu           sync.Mutex
	code         string
	offline      bool
	noUoT        bool
	listenPacket func() (net.PacketConn, error)
}

// SetCode changes the pairing code. The empty code plays a proxy that wants no
// authentication.
func (p *Phone) SetCode(code string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.code = code
}

// SetOffline cuts the phone off from the internet.
func (p *Phone) SetOffline(offline bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.offline = offline
}

// SetUoT chooses between a phone that knows UDP over TCP (the default) and a
// proxy that takes the magic name for a real one.
func (p *Phone) SetUoT(on bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.noUoT = !on
}

// SetListenPacket says how to open a UDP socket on the internet.
func (p *Phone) SetListenPacket(listen func() (net.PacketConn, error)) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.listenPacket = listen
}

func (p *Phone) openSocket() (net.PacketConn, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.listenPacket()
}

func (p *Phone) settings() (code string, offline, noUoT bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.code, p.offline, p.noUoT
}

// Serve accepts connections until l is closed.
func (p *Phone) Serve(l net.Listener) {
	for {
		conn, err := l.Accept()
		if err != nil {
			return
		}
		go p.ServeConn(conn)
	}
}

// ServeConn serves one connection to its end.
func (p *Phone) ServeConn(conn net.Conn) {
	p.Open.Add(1)
	defer p.Open.Add(-1)
	defer conn.Close()

	r := bufio.NewReader(conn)
	if !p.authenticate(conn, r) {
		return
	}
	p.Logins.Add(1)

	pipelined := r.Buffered() > 0
	head := take(r, 4)
	if head == nil {
		return // a login without a request is a health check
	}
	target, domain, ok := readAddr(r, head[3], socksTypes)
	if !ok {
		conn.Write(reply(8))
		return
	}
	p.Requests.Add(1)
	if pipelined {
		p.Pipelined.Add(1)
	}

	_, offline, noUoT := p.settings()
	connects := head[1] == 1 || head[1] == 0x81
	switch {
	case head[1] == 1 && domain == "sp.v2.udp-over-tcp.arpa" && !noUoT:
		p.Streams.Add(1)
		conn.Write(reply(0))
		p.serveUoT(conn, r)
	case connects && offline:
		conn.Write(reply(3))
	case connects && domain != "":
		conn.Write(reply(4))
	case head[1] == 1:
		p.connect(conn, r, conn, target)
	case head[1] == 0x81:
		stream := &framed{Conn: conn, r: r}
		p.connect(conn, stream, stream, target)
	case head[1] == 3 && p.Associate:
		p.Streams.Add(1)
		p.serveAssociation(conn, r)
	default:
		conn.Write(reply(7))
	}
}

func (p *Phone) authenticate(conn net.Conn, r *bufio.Reader) bool {
	code, _, _ := p.settings()
	want := byte(2)
	if code == "" {
		want = 0
	}
	greeting := take(r, 2)
	if greeting == nil || greeting[0] != 5 {
		return false
	}
	if !bytes.Contains(take(r, int(greeting[1])), []byte{want}) {
		conn.Write([]byte{5, 0xff})
		return false
	}
	p.forgetRest(r)
	conn.Write([]byte{5, want})
	if want == 0 {
		return true
	}

	var user, pass []byte
	head := take(r, 2)
	if head == nil {
		return false
	}
	user = take(r, int(head[1]))
	if size := take(r, 1); size != nil {
		pass = take(r, int(size[0]))
	}
	p.forgetRest(r)
	if head[0] != 1 || string(user) != "tab" || string(pass) != code {
		p.Rejected.Add(1)
		conn.Write([]byte{1, 1})
		time.Sleep(time.Second)
		return false
	}
	conn.Write([]byte{1, 0})
	return true
}

func (p *Phone) forgetRest(r *bufio.Reader) {
	if p.NoPipelining {
		r.Discard(r.Buffered())
	}
}

func take(r io.Reader, n int) []byte {
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil
	}
	return b
}

func reply(code byte) []byte { return []byte{5, code, 0, 1, 0, 0, 0, 0, 0, 0} }

// The codes for IPv4, domain and IPv6 differ between SOCKS and UoT frames.
var (
	socksTypes = [3]byte{1, 3, 4}
	frameTypes = [3]byte{0, 2, 1}
)

func readAddr(r io.Reader, atyp byte, types [3]byte) (a netip.AddrPort, domain string, ok bool) {
	size := 0
	switch atyp {
	case types[0]:
		size = 4
	case types[1]:
		n := take(r, 1)
		if n == nil {
			return a, "", false
		}
		size = int(n[0])
	case types[2]:
		size = 16
	default:
		return a, "", false
	}
	b := take(r, size+2)
	if b == nil {
		return a, "", false
	}
	host, port := b[:size], binary.BigEndian.Uint16(b[size:])
	if atyp == types[1] {
		return a, string(host), true
	}
	ip, _ := netip.AddrFromSlice(host)
	return netip.AddrPortFrom(ip, port), "", true
}

// connect answers on conn and then forwards what comes from r, and to w.
func (p *Phone) connect(conn net.Conn, r io.Reader, w net.Conn, target netip.AddrPort) {
	up, err := p.Dial(target)
	if err != nil {
		code := Refusal(1)
		errors.As(err, &code)
		conn.Write(reply(byte(code)))
		return
	}
	defer up.Close()
	if _, err := conn.Write(reply(0)); err != nil {
		return
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		forward(up, r, conn)
	}()
	forward(w, up, up)
	<-done
}

// forward copies until the end and passes it on as a half-close. An error, or
// an end that cannot be passed on, ends both directions.
func forward(dst net.Conn, src io.Reader, from net.Conn) {
	_, err := io.Copy(dst, src)
	if half, ok := dst.(interface{ CloseWrite() error }); ok && err == nil {
		half.CloseWrite()
		return
	}
	reset(dst)
	reset(from)
}

func reset(c net.Conn) {
	for {
		outer, ok := c.(interface{ NetConn() net.Conn })
		if !ok {
			break
		}
		c = outer.NetConn()
	}
	if tcp, ok := c.(*net.TCPConn); ok {
		tcp.SetLinger(0)
	}
	c.Close()
}

func (p *Phone) serveUoT(conn net.Conn, r *bufio.Reader) {
	head := take(r, 2)
	if head == nil || head[0] != 0 {
		return // one fixed destination: the engine never asks for that
	}
	if _, _, ok := readAddr(r, head[1], socksTypes); !ok {
		return
	}
	out, err := p.openSocket()
	if err != nil {
		return
	}
	defer out.Close()

	go func() {
		defer conn.Close()
		b := make([]byte, 64<<10)
		for {
			n, from, err := out.ReadFrom(b)
			if err != nil {
				return
			}
			frame := appendAddr([]byte{frameTypes[0]}, from)
			frame = binary.BigEndian.AppendUint16(frame, uint16(n))
			if _, err := conn.Write(append(frame, b[:n]...)); err != nil {
				return
			}
		}
	}()

	for {
		atyp := take(r, 1)
		if atyp == nil {
			return
		}
		to, _, ok := readAddr(r, atyp[0], frameTypes)
		if !ok {
			return
		}
		size := take(r, 2)
		if size == nil {
			return
		}
		payload := take(r, int(binary.BigEndian.Uint16(size)))
		if payload == nil {
			return
		}
		out.WriteTo(payload, net.UDPAddrFromAddrPort(to))
	}
}

func (p *Phone) serveAssociation(conn net.Conn, r *bufio.Reader) {
	relay, err := net.ListenUDP("udp4", &net.UDPAddr{IP: conn.LocalAddr().(*net.TCPAddr).IP})
	if err != nil {
		conn.Write(reply(1))
		return
	}
	defer relay.Close()
	out, err := p.openSocket()
	if err != nil {
		conn.Write(reply(1))
		return
	}
	defer out.Close()

	bound := reply(0) // from 0.0.0.0, as many proxy apps say
	binary.BigEndian.PutUint16(bound[8:], uint16(relay.LocalAddr().(*net.UDPAddr).Port))
	conn.Write(bound)

	var client atomic.Pointer[net.UDPAddr]
	go func() {
		b := make([]byte, 64<<10)
		for {
			n, from, err := relay.ReadFromUDP(b)
			if err != nil {
				return
			}
			client.Store(from)
			body := bytes.NewReader(b[:n])
			head := take(body, 4)
			if head == nil || head[2] != 0 {
				continue
			}
			if to, _, ok := readAddr(body, head[3], socksTypes); ok {
				out.WriteTo(b[n-body.Len():n], net.UDPAddrFromAddrPort(to))
			}
		}
	}()
	go func() {
		b := make([]byte, 64<<10)
		for {
			n, from, err := out.ReadFrom(b)
			if err != nil {
				return
			}
			frame := appendAddr([]byte{0, 0, 0, socksTypes[0]}, from)
			relay.WriteToUDP(append(frame, b[:n]...), client.Load())
		}
	}()
	io.Copy(io.Discard, r)
}

func appendAddr(b []byte, a net.Addr) []byte {
	from := a.(*net.UDPAddr).AddrPort()
	b = append(b, from.Addr().Unmap().AsSlice()...)
	return binary.BigEndian.AppendUint16(b, from.Port())
}
