// Package window lets a single download use more of the link to the phone.
//
// Android gives a device that has nothing but a VPN small receive buffers, 110 KB
// at most (net.ipv4.tcp_rmem). A connection then gets 40 to 55 KB per round trip,
// about 40 Mbit/s when the phone is 10 ms away, however fast the link is.
//
// A window that is always larger does harm. On a weak link everything that is on
// the way waits in one queue, and new connections give up behind it. So the
// window of each connection follows its speed.
package window

import (
	"fmt"
	"io"
	"math"
	"net"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const (
	weak    = 42 << 10   // the window on a weak link, what Android gives anyway
	normal  = 64 << 10   // the window of a new connection
	largest = 2 * normal // the handshake allows no more than twice the first window

	// The buffer holds whole packets, which may take four times the memory of
	// their data. When they do not fit, the window collapses, and kernel 6.1 may
	// never open it again.
	buffer = 4 * largest

	// The window is what arrives in this time. It has to be longer than a round
	// trip, or the window would not grow. It is also the longest queue that a
	// fast connection builds.
	interval = 30 * time.Millisecond

	// queued is a round trip between two devices in one room that only a queue
	// can explain.
	queued = 80 * time.Millisecond
)

// Prepare makes room for a larger window. It has to be called before the socket
// connects: newer kernels offer as much as the buffer holds in the handshake.
func Prepare(fd int) {
	var system unix.Utsname
	unix.Uname(&system)
	if !canShrink(unix.ByteSliceToString(system.Release[:])) || systemLimit() >= largest {
		return
	}
	// A large buffer does harm without a limit for the window.
	if unix.SetsockoptInt(fd, unix.IPPROTO_TCP, unix.TCP_WINDOW_CLAMP, normal) == nil {
		unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF, buffer/2) // the kernel doubles it
	}
}

// canShrink tells whether a window becomes smaller when its limit does. Before
// Linux 5.15 it only stops to grow.
func canShrink(release string) bool {
	var major, minor int
	fmt.Sscanf(release, "%d.%d", &major, &minor)
	return major > 5 || major == 5 && minor >= 15
}

// systemLimit is the largest buffer that the system gives a connection by itself,
// the last number of net.ipv4.tcp_rmem. Android does not let apps read that, but
// no socket can wait for more than half of it.
var systemLimit = func() int {
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return math.MaxInt
	}
	defer unix.Close(fd)
	if unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVLOWAT, math.MaxInt32) != nil {
		return math.MaxInt
	}
	half, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVLOWAT)
	if err != nil || half > math.MaxInt/2 {
		return math.MaxInt
	}
	return 2 * half
}

// Follow reads from a connection and lets its window follow the speed. It leaves
// a connection alone that has no larger buffer from Prepare.
func Follow(conn net.Conn) io.Reader {
	tcp, ok := conn.(*net.TCPConn)
	if !ok {
		return conn
	}
	raw, err := tcp.SyscallConn()
	if err != nil {
		return conn
	}
	r := &reader{conn: conn, raw: raw, window: normal}
	raw.Control(func(fd uintptr) {
		size, err := unix.GetsockoptInt(int(fd), unix.SOL_SOCKET, unix.SO_RCVBUF)
		if err == nil && size > systemLimit() {
			r.most = size / 4 // less than largest if the system allowed less
		}
	})
	if r.most < normal {
		return conn
	}
	return r
}

type reader struct {
	conn     net.Conn
	raw      syscall.RawConn
	window   int
	most     int // the largest window that the buffer has room for
	received int // since the window was set
	since    time.Time
}

func (r *reader) Read(b []byte) (int, error) {
	n, err := r.conn.Read(b)
	r.received += n
	// After a full read there is more to read. Then it is not the window that
	// limits the speed, and kernels before 6.1.68 would keep the window as small
	// as the waiting data leaves it.
	if passed := time.Since(r.since); passed >= interval && n < len(b) {
		r.adjust(int(int64(r.received) * int64(interval) / int64(passed)))
		r.since, r.received = time.Now(), 0
	}
	return n, err
}

// adjust sets the window. fresh is how much arrives in one interval.
func (r *reader) adjust(fresh int) {
	r.raw.Control(func(fd uintptr) {
		waiting := false
		if info, err := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO); err == nil {
			// The round trip also looks long after a pause of the server. But then
			// there is not much on the way.
			trip := time.Duration(info.Rcv_rtt) * time.Microsecond
			waiting = trip > queued && int64(fresh)*int64(trip)/int64(interval) > int64(r.window/2)
		}
		r.window = next(r.window, fresh, r.most, waiting)
		// Newer kernels forget it when larger packets come than before. So set it
		// even if it is the same.
		unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_WINDOW_CLAMP, r.window)
	})
}

// next is the window after one in which fresh bytes arrived. It is normal or
// more, as the speed needs it, except when packets wait in a queue. Then it
// slowly goes down to weak: a short pause of the Wi-Fi looks the same, and kernel
// 6.1 may not open a window again if the packets take much memory.
func next(window, fresh, most int, waiting bool) int {
	least := min(window, normal)
	if waiting {
		least = max(weak, least-least/32)
	}
	return min(max(least, fresh), most)
}
