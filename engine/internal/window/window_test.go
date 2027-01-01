package window

import (
	"fmt"
	"io"
	"net"
	"os"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// connect makes a connection on a system with these receive buffers.
func connect(t *testing.T, limit int) (client, server net.Conn) {
	before := systemLimit
	systemLimit = func() int { return limit }
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	dialer := net.Dialer{Control: func(_, _ string, c syscall.RawConn) error {
		return c.Control(func(fd uintptr) { Prepare(int(fd)) })
	}}
	client, err = dialer.Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	server, err = listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		client.Close()
		server.Close()
		systemLimit = before
	})
	return client, server
}

func TestWindowFollowsTheSpeed(t *testing.T) {
	client, server := connect(t, 110208)
	r, ok := Follow(client).(*reader)
	if !ok {
		t.Fatal("the connection got no larger buffer")
	}
	if r.most <= normal || r.most > largest {
		t.Errorf("the window may grow to %d", r.most)
	}

	go func() {
		defer server.Close()
		for start := time.Now(); time.Since(start) < 300*time.Millisecond; {
			if _, err := server.Write(make([]byte, 64<<10)); err != nil {
				return
			}
		}
		for range 10 { // a slow end
			time.Sleep(interval / 2)
			server.Write([]byte("."))
		}
	}()

	top, buf := 0, make([]byte, 1<<20)
	for {
		_, err := r.Read(buf)
		top = max(top, r.window)
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	if top != r.most {
		t.Errorf("the window of a fast download grew to %d, not to %d", top, r.most)
	}
	if r.window != normal {
		t.Errorf("the window is %d after a slow end, not %d", r.window, normal)
	}
	if got := option(t, client, unix.IPPROTO_TCP, unix.TCP_WINDOW_CLAMP); got != normal {
		t.Errorf("the system knows a window of %d, not %d", got, normal)
	}
}

func TestWindowStaysWhileDataIsWaiting(t *testing.T) {
	client, server := connect(t, 110208)
	r := Follow(client).(*reader)
	server.Write(make([]byte, 3000))
	r.Read(make([]byte, 1000))
	if !r.since.IsZero() {
		t.Error("the window was set after a read that left something")
	}
	r.Read(make([]byte, 10000))
	if r.since.IsZero() {
		t.Error("the window was not set after everything was read")
	}
}

func TestOtherConnectionsStayAsTheyAre(t *testing.T) {
	client, _ := connect(t, 2<<20) // an ordinary Wi-Fi
	if size := option(t, client, unix.SOL_SOCKET, unix.SO_RCVBUF); size == buffer {
		t.Error("the system can no longer adjust the buffer")
	}
	client.(*net.TCPConn).SetReadBuffer(400 << 10) // as the system does it there
	if Follow(client) != io.Reader(client) {
		t.Error("the window follows although the system has large buffers")
	}
	systemLimit = func() int { return 110208 }
	udp, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM, 0) // as for a UDP relay
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(udp)
	before, _ := unix.GetsockoptInt(udp, unix.SOL_SOCKET, unix.SO_RCVBUF)
	Prepare(udp)
	if size, _ := unix.GetsockoptInt(udp, unix.SOL_SOCKET, unix.SO_RCVBUF); size != before {
		t.Errorf("the buffer of a UDP socket went from %d to %d", before, size)
	}
	pipe, _ := net.Pipe()
	if Follow(pipe) != io.Reader(pipe) {
		t.Error("something without a window got one")
	}
}

func option(t *testing.T, conn net.Conn, level, name int) int {
	raw, err := conn.(*net.TCPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var value int
	raw.Control(func(fd uintptr) { value, err = unix.GetsockoptInt(int(fd), level, name) })
	if err != nil {
		t.Fatal(err)
	}
	return value
}

func TestNext(t *testing.T) {
	const kb = 1 << 10
	for _, test := range []struct {
		name          string
		window, fresh int
		waiting       bool
		want          int
	}{
		{"nothing to do", normal, 0, false, normal},
		{"fast", normal, 100 * kb, false, 100 * kb},
		{"faster than the buffer allows", 100 * kb, 900 * kb, false, largest},
		{"slow again", largest, 20 * kb, false, normal},
		{"slow with a queue", largest, 20 * kb, true, 62 * kb},
		{"the queue is still there", 43 * kb, 20 * kb, true, weak},
		{"fast with a queue", normal, 100 * kb, true, 100 * kb},
		{"the queue is gone", weak, 20 * kb, false, weak},
		{"fast after a queue", weak, 90 * kb, false, 90 * kb},
	} {
		if got := next(test.window, test.fresh, largest, test.waiting); got != test.want {
			t.Errorf("%s: %d, want %d", test.name, got, test.want)
		}
	}
}

func TestSystemLimit(t *testing.T) {
	text, err := os.ReadFile("/proc/sys/net/ipv4/tcp_rmem")
	if err != nil {
		t.Skip(err)
	}
	var least, normal, most int
	fmt.Sscan(string(text), &least, &normal, &most)
	if got := systemLimit(); got != most {
		t.Errorf("the limit is %d, not %d", got, most)
	}
}

func TestOldKernelsCannotShrinkAWindow(t *testing.T) {
	for release, want := range map[string]bool{
		"4.19.191": false, "5.10.198-android12-9": false, "5.14.0": false, "": false,
		"5.15.0": true, "6.1.162-android14-11": true, "6.18": true, "7.0.0-rc1": true,
	} {
		if canShrink(release) != want {
			t.Errorf("Linux %q: %v", release, !want)
		}
	}
}
