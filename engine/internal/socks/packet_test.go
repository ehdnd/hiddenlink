package socks

import (
	"bufio"
	"bytes"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestDatagrams(t *testing.T) {
	for _, mode := range []UDPMode{UDPOverTCP, UDPAssociate} {
		t.Run(string(mode), func(t *testing.T) {
			phone, s := startPhone(t, "123456")
			phone.Associate = true
			first := netip.MustParseAddrPort("192.0.2.1:443")
			second := netip.MustParseAddrPort("198.51.100.7:4433")
			conn, err := s.OpenPacketConn(t.Context(), mode, first)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			payloads := map[netip.AddrPort]string{first: "one", second: strings.Repeat("two", 3000)}
			for to, payload := range payloads {
				if err := conn.Send([]byte(payload), to); err != nil {
					t.Fatal(err)
				}
				got, from, err := conn.Receive()
				if err != nil || from != to || string(got) != payload {
					t.Fatalf("got %d bytes from %v, %v; want %d from %v", len(got), from, err, len(payload), to)
				}
			}
			if err := conn.Send(nil, first); err != nil {
				t.Fatal(err)
			}
			if got, from, err := conn.Receive(); err != nil || from != first || len(got) != 0 {
				t.Fatalf("empty datagram: got %d bytes from %v, %v", len(got), from, err)
			}
			if n := phone.Streams.Load(); n != 1 {
				t.Errorf("%d streams for one socket", n)
			}
		})
	}
}

func TestNoUDP(t *testing.T) {
	phone, s := startPhone(t, "123456")
	phone.SetUoT(false)
	if _, err := s.OpenPacketConn(t.Context(), UDPOverTCP, anywhere); err != ReplyError(4) {
		t.Errorf("UoT: %v", err)
	}
	if _, err := s.OpenPacketConn(t.Context(), UDPAssociate, anywhere); err != ReplyError(7) {
		t.Errorf("ASSOCIATE: %v", err)
	}
	if _, err := s.OpenPacketConn(t.Context(), UDPNone, anywhere); err == nil {
		t.Error("opened a socket without UDP")
	}
}

// The request header uses the address types of SOCKS, the frames have their own.
func TestUoTWireFormat(t *testing.T) {
	near, far := net.Pipe()
	defer far.Close()
	conn := newUoTConn(near, netip.MustParseAddrPort("192.0.2.1:53"))
	defer conn.Close()

	written := make(chan string)
	go func() {
		b := make([]byte, 100)
		for {
			n, err := far.Read(b)
			if err != nil {
				return
			}
			written <- string(b[:n])
		}
	}()
	go conn.Send([]byte("abc"), netip.MustParseAddrPort("192.0.2.1:53"))
	if got, want := <-written, "\x00"+"\x01\xc0\x00\x02\x01\x00\x35"+"\x00\xc0\x00\x02\x01\x00\x35"+"\x00\x03abc"; got != want {
		t.Errorf("first datagram: %q\nwant %q", got, want)
	}
	go conn.Send([]byte("de"), netip.MustParseAddrPort("[2001:db8::1]:443"))
	if got, want := <-written, "\x01\x20\x01\x0d\xb8\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x01\xbb"+"\x00\x02de"; got != want {
		t.Errorf("second datagram: %q\nwant %q", got, want)
	}

	go io.WriteString(far, "\x02\x04host\x00\x35"+"\x00\x01x"+ // a name cannot be the source of a datagram
		"\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\xc0\x00\x02\x01\x00\x35"+"\x00\x01y"+
		"\x00\xc0\x00\x02\x02\x00\x35"+"\x00\x00"+
		"\x07")
	for _, want := range []struct{ payload, from string }{{"y", "192.0.2.1:53"}, {"", "192.0.2.2:53"}} {
		payload, from, err := conn.Receive()
		if err != nil || string(payload) != want.payload || from.String() != want.from {
			t.Errorf("got %q from %v, %v; want %q from %s", payload, from, err, want.payload, want.from)
		}
	}
	if _, _, err := conn.Receive(); err != ErrProtocol {
		t.Errorf("unknown address type: %v", err)
	}
}

func TestUoTTruncatedStream(t *testing.T) {
	whole := "\x00\xc0\x00\x02\x01\x00\x35\x00\x03abc"
	for n := range len(whole) {
		c := &uotConn{r: bufio.NewReader(strings.NewReader(whole[:n]))}
		if _, _, err := c.Receive(); err != io.EOF && err != io.ErrUnexpectedEOF {
			t.Errorf("%d bytes: %v", n, err)
		}
	}
}

func TestAssociateWireFormat(t *testing.T) {
	relay, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer relay.Close()
	port := relay.LocalAddr().(*net.UDPAddr).Port
	request := make(chan []byte, 1)
	hangUp := make(chan struct{})
	s := serve(t, func(control net.Conn) {
		defer control.Close()
		io.ReadFull(control, make([]byte, 4))
		control.Write([]byte{5, 0})
		b := make([]byte, 10)
		io.ReadFull(control, b)
		request <- b
		control.Write([]byte{5, 0, 0, 1, 10, 1, 2, 3, byte(port >> 8), byte(port)}) // an address we cannot reach
		<-hangUp
	}, "")

	conn, err := s.OpenPacketConn(t.Context(), UDPAssociate, anywhere)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if got, want := <-request, []byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0}; !bytes.Equal(got, want) {
		t.Errorf("request %v, want %v", got, want)
	}

	if err := conn.Send([]byte("abc"), anywhere); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 100)
	relay.SetReadDeadline(time.Now().Add(5 * time.Second))
	n, client, err := relay.ReadFromUDP(b)
	if want := "\x00\x00\x00\x01\xc0\x00\x02\x01\x00\x50abc"; err != nil || string(b[:n]) != want {
		t.Fatalf("relayed %q, %v; want %q", b[:n], err, want)
	}

	for _, d := range []string{
		"\x00\x00\x01\x01\xc0\x00\x02\x01\x00\x50fragment",
		"\x00\x00",
		"\x00\x00\x00\x01\xc0\x00",
		"\x00\x00\x00\x03\x04host\x00\x50name",
		"\x00\x00\x00\x01\xc0\x00\x02\x02\x00\x51good",
	} {
		relay.WriteToUDP([]byte(d), client)
	}
	payload, from, err := conn.Receive()
	if err != nil || string(payload) != "good" || from.String() != "192.0.2.2:81" {
		t.Fatalf("got %q from %v, %v", payload, from, err)
	}

	close(hangUp)
	if _, _, err := conn.Receive(); err == nil {
		t.Error("the association outlived its control connection")
	}
}

func TestPause(t *testing.T) {
	for _, test := range []struct {
		name string
		info unix.TCPInfo // Rto in microseconds, Last_data_sent in milliseconds
		want time.Duration
	}{
		{"everything has arrived", unix.TCPInfo{Backoff: 0, Rto: 204_000, Last_data_sent: 9000}, 0},
		{"the first attempt is on its way", unix.TCPInfo{Unacked: 1, Rto: 204_000, Last_data_sent: 20}, 0},
		{"just sent again", unix.TCPInfo{Unacked: 1, Backoff: 4, Rto: 3_264_000}, 3264 * time.Millisecond},
		{"sent again a while ago", unix.TCPInfo{Unacked: 1, Backoff: 4, Rto: 3_264_000, Last_data_sent: 3000}, 264 * time.Millisecond},
		{"stuck in our own queue", unix.TCPInfo{Unacked: 1, Backoff: 4, Rto: 3_264_000, Last_data_sent: 4000}, 2528 * time.Millisecond},
		{"overdue", unix.TCPInfo{Unacked: 1, Backoff: 4, Rto: 3_264_000, Last_data_sent: 9000}, 0},
	} {
		if got := pause(&test.info); got != test.want {
			t.Errorf("%s: %v, want %v", test.name, got, test.want)
		}
	}
}
