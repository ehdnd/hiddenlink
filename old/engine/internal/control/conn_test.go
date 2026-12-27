package control

import (
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// pair returns our end wrapped in a Conn and the app's end as a raw socket.
func pair(t *testing.T) (*Conn, *net.UnixConn) {
	t.Helper()
	name := fmt.Sprintf("hl-control-%d-%s", os.Getpid(), t.Name())
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: "@" + name, Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	c, err := Dial(name)
	if err != nil {
		t.Fatal(err)
	}
	app, err := l.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); app.Close() })
	return c, app
}

// send writes s in one system call with the read ends of n new pipes attached,
// and returns the write ends.
func send(t *testing.T, app *net.UnixConn, s string, n int) []*os.File {
	t.Helper()
	var ends []*os.File
	var fds []int
	for range n {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		defer r.Close()
		t.Cleanup(func() { w.Close() })
		fds = append(fds, int(r.Fd()))
		ends = append(ends, w)
	}
	var oob []byte
	if n > 0 {
		oob = unix.UnixRights(fds...)
	}
	if _, _, err := app.WriteMsgUnix([]byte(s), oob, nil); err != nil {
		t.Fatal(err)
	}
	return ends
}

func expectLine(t *testing.T, c *Conn, want string) {
	t.Helper()
	got, err := c.ReadLine()
	if err != nil || string(got) != want {
		t.Fatalf("ReadLine = %q, %v; want %q", got, err, want)
	}
}

// expectFD checks that the line has a descriptor and that it is the other end of w.
func expectFD(t *testing.T, c *Conn, w *os.File) {
	t.Helper()
	fd, ok := c.TakeFD()
	if !ok {
		t.Fatal("no descriptor")
	}
	defer unix.Close(fd)
	if flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); err != nil || flags&unix.FD_CLOEXEC == 0 {
		t.Errorf("close-on-exec is not set: flags %d, %v", flags, err)
	}
	if _, err := w.WriteString("x"); err != nil {
		t.Fatalf("the descriptor is not the read end of this pipe: %v", err)
	}
	b := make([]byte, 1)
	if n, err := unix.Read(fd, b); n != 1 || err != nil || b[0] != 'x' {
		t.Fatalf("read %d %v %q through the descriptor", n, err, b)
	}
}

// expectClosed checks that nobody holds the read end of w any more.
func expectClosed(t *testing.T, w *os.File) {
	t.Helper()
	if _, err := w.WriteString("x"); !errors.Is(err, unix.EPIPE) {
		t.Errorf("a descriptor nobody took is still open (write: %v)", err)
	}
}

func TestLines(t *testing.T) {
	c, app := pair(t)
	send(t, app, "one\ntwo\nthr", 0)
	expectLine(t, c, "one")
	expectLine(t, c, "two")
	send(t, app, "ee\n\n", 0)
	expectLine(t, c, "three")
	expectLine(t, c, "")
	app.Close()
	if _, err := c.ReadLine(); err != io.EOF {
		t.Fatalf("error after close: %v", err)
	}
}

func TestClosedWithoutReading(t *testing.T) {
	c, app := pair(t)
	send(t, app, "last words\n", 0)
	if err := c.Write("nobody reads this"); err != nil {
		t.Fatal(err)
	}
	app.Close()
	expectLine(t, c, "last words")
	if _, err := c.ReadLine(); err != io.EOF {
		t.Fatalf("error after close: %v", err)
	}
}

func TestLineTooLong(t *testing.T) {
	c, app := pair(t)
	go app.Write([]byte(strings.Repeat("x", 2*maxLine)))
	if _, err := c.ReadLine(); err != errLineTooLong {
		t.Fatalf("got %v", err)
	}
}

func TestLongestLine(t *testing.T) {
	c, app := pair(t)
	want := strings.Repeat("x", maxLine-1)
	go app.Write([]byte(want + "\n"))
	expectLine(t, c, want)
}

func TestFDWithItsLine(t *testing.T) {
	c, app := pair(t)
	w := send(t, app, "tun\n", 1)
	expectLine(t, c, "tun")
	expectFD(t, c, w[0])
	if _, ok := c.TakeFD(); ok {
		t.Error("the descriptor was handed out twice")
	}
}

func TestFDInTheMiddleOfOtherLines(t *testing.T) {
	c, app := pair(t)
	send(t, app, "config\nne", 0)
	w := send(t, app, "ts\ntun\n", 1)
	send(t, app, "after\n", 0)
	for _, line := range []string{"config", "nets", "tun"} {
		expectLine(t, c, line)
	}
	expectFD(t, c, w[0])
	expectLine(t, c, "after")
	if _, ok := c.TakeFD(); ok {
		t.Error("a descriptor came with the wrong line")
	}
}

func TestFDWithPartialLine(t *testing.T) {
	c, app := pair(t)
	w := send(t, app, "nets\ntu", 1)
	expectLine(t, c, "nets")
	send(t, app, "n\n", 0)
	expectLine(t, c, "tun")
	expectFD(t, c, w[0])
}

func TestFDWhenAnotherLineFollowsInTheSameWrite(t *testing.T) {
	c, app := pair(t)
	w := send(t, app, "tun\nnets\n", 1)
	expectLine(t, c, "tun")
	expectFD(t, c, w[0])
	expectLine(t, c, "nets")
}

func TestStrayFDsAreClosed(t *testing.T) {
	c, app := pair(t)
	first := send(t, app, "con", 1)
	send(t, app, "fig\n", 0)
	second := send(t, app, "tun\n", 2)
	third := send(t, app, "never fini", 1)

	expectLine(t, c, "config")
	expectLine(t, c, "tun")
	expectClosed(t, first[0])
	expectFD(t, c, second[0])

	app.CloseWrite()
	if _, err := c.ReadLine(); err != io.EOF {
		t.Fatalf("got %v", err)
	}
	expectClosed(t, second[1])
	c.Close()
	expectClosed(t, third[0])
}

func TestWrite(t *testing.T) {
	c, app := pair(t)
	if err := c.Write(map[string]any{"t": "hello", "version": "1"}); err != nil {
		t.Fatal(err)
	}
	b := make([]byte, 100)
	n, err := app.Read(b)
	if want := `{"t":"hello","version":"1"}` + "\n"; err != nil || string(b[:n]) != want {
		t.Fatalf("got %q, %v", b[:n], err)
	}
}
