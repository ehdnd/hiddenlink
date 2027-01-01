package tunnel

import (
	"context"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/waiter"

	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/window"
)

const (
	maxFlows    = 1024
	linkTimeout = 5 * time.Second // to wait for the link before a new flow fails

	smallBuffer = 4 << 10 // most connections are idle most of the time
	largeBuffer = 32 << 10

	idleKeepAlive = 5 * time.Minute

	probeTime = 5 * time.Second
)

// ProxyKeepAlive checks idle connections to the phone, because a phone that was
// restarted knows nothing of them, and the apps wait for messages that never
// come. The phone keeps a connection for a minute while it is away. By then the
// system has asked up to five times in vain, and probing adds three. The count
// has to be higher, or the system gives up what the phone still has. A phone that
// stays away is given up sooner by the link.
var ProxyKeepAlive = net.KeepAliveConfig{Enable: true, Idle: 2 * time.Minute, Interval: 15 * time.Second, Count: 10}

// probing makes the system ask at once on an idle connection, and up to three
// times until there is an answer: the link may still be poor, and the phone
// limits how many resets it sends. ProxyKeepAlive is back after probeTime.
var probing = net.KeepAliveConfig{Enable: true, Idle: probeTime, Interval: 2 * time.Second, Count: ProxyKeepAlive.Count}

// halfClosedAlive is how often we check whether an app that has ended its side
// still wants the rest. The system drops such connections of apps that are gone
// without telling us. It is a variable for the sake of the tests.
var halfClosedAlive = time.Minute

// serveTCP carries one connection of an app, from its SYN to its end.
func (t *Tunnel) serveTCP(r *tcp.ForwarderRequest) {
	if !t.enter() {
		r.Complete(true)
		return
	}
	defer t.wg.Done()
	select {
	case t.flows <- struct{}{}:
		defer func() { <-t.flows }()
	default:
		r.Complete(true)
		return
	}

	target := addrPort(r.ID().LocalAddress, r.ID().LocalPort)
	switch {
	case target.Addr() == t.DNS() && target.Port() == dnsPort:
		if app := accept(r); app != nil {
			defer app.Close()
			t.serveDNS(app)
		}
	case target.Addr() == t.DNS(), !routable(target.Addr()):
		r.Complete(true)
	default:
		t.forwardTCP(r, target)
	}
}

func (t *Tunnel) forwardTCP(r *tcp.ForwarderRequest, target netip.AddrPort) {
	ctx, cancel := context.WithCancel(t.ctx)
	defer cancel()
	path, err := t.waitForLink(ctx)
	if err != nil {
		r.Complete(true)
		return
	}
	stop := context.AfterFunc(path.Life, cancel)
	defer stop()

	conn, err := path.Server.Connect(ctx, target)
	if err != nil {
		r.Complete(true)
		return
	}
	proxy := conn.(*net.TCPConn)
	defer proxy.Close()
	app := accept(r)
	if app == nil {
		return
	}
	defer app.Close()

	t.Stats.TCP.Add(1)
	defer t.Stats.TCP.Add(-1)
	reset := func() {
		app.endpoint.Abort()
		proxy.SetLinger(0)
		proxy.Close()
	}
	stopReset := context.AfterFunc(ctx, reset)
	defer stopReset()
	defer t.probeLater(proxy)()
	t.relay(app, proxy, reset)
}

// probeLater includes a connection in what Probe checks, until the returned
// function is called.
func (t *Tunnel) probeLater(proxy *net.TCPConn) (forget func()) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.proxies[proxy] = struct{}{}
	return func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		delete(t.proxies, proxy)
	}
}

// Probe asks the phone about the TCP connections that have been quiet, after it
// has been away. It may have given up some of them, and could not tell us. An
// app that is waiting for data would not learn that for minutes. When there is
// data on the way, the system asks nothing, but sends that again.
func (t *Tunnel) Probe() {
	t.mu.Lock()
	defer t.mu.Unlock()
	for proxy := range t.proxies {
		ask(proxy)
	}
	t.probes++
	latest := t.probes
	time.AfterFunc(probeTime, func() {
		t.mu.Lock()
		defer t.mu.Unlock()
		if t.probes != latest {
			return // the phone was away again and is being asked again
		}
		for proxy := range t.proxies {
			proxy.SetKeepAliveConfig(ProxyKeepAlive)
		}
	})
}

// ask sets the idle time last. The system may ask as soon as it knows that, and
// plans the next question by the interval it knows then: once in a while that was
// still the old one, and a dead connection stayed unnoticed for two minutes.
func ask(proxy interface {
	SetKeepAliveConfig(net.KeepAliveConfig) error
}) {
	rest := probing
	rest.Idle = -1 // as it is
	proxy.SetKeepAliveConfig(rest)
	proxy.SetKeepAliveConfig(probing)
}

func (t *Tunnel) waitForLink(ctx context.Context) (*link.Path, error) {
	ctx, cancel := context.WithTimeout(ctx, linkTimeout)
	defer cancel()
	return t.Link.Wait(ctx)
}

// appConn is the connection between an app and us.
type appConn struct {
	*gonet.TCPConn
	endpoint tcpip.Endpoint
	events   *waiter.Queue
}

// accept completes the handshake with the app. It returns nil if the app has
// given up.
func accept(r *tcp.ForwarderRequest) *appConn {
	events := &waiter.Queue{}
	endpoint, err := r.CreateEndpoint(events)
	r.Complete(err != nil)
	if err != nil {
		return nil
	}
	app := &appConn{gonet.NewTCPConn(events, endpoint), endpoint, events}
	app.keepAlive(idleKeepAlive)
	return app
}

func (c *appConn) keepAlive(idle time.Duration) {
	option := tcpip.KeepaliveIdleOption(idle)
	c.endpoint.SetSockOpt(&option)
	c.endpoint.SocketOptions().SetKeepAlive(true)
}

func (c *appConn) state() tcp.EndpointState { return tcp.EndpointState(c.endpoint.State()) }

// Read does not mistake a reset for the end of the data. The network stack
// reports a reset only once, which may have been to a Write.
func (c *appConn) Read(b []byte) (int, error) {
	n, err := c.TCPConn.Read(b)
	if err == io.EOF && c.state() == tcp.StateError {
		err = net.ErrClosed
	}
	return n, err
}

// lostBefore waits for done after the app has ended its side, when nobody reads
// from the connection any more. It reports whether the connection broke first.
// We must not end our side before done.
func (c *appConn) lostBefore(done <-chan struct{}) bool {
	entry, hangup := waiter.NewChannelEntry(waiter.EventHUp)
	c.events.EventRegister(&entry)
	defer c.events.EventUnregister(&entry)
	c.keepAlive(halfClosedAlive)
	for {
		if s := c.state(); s == tcp.StateClose || s == tcp.StateError {
			select {
			case <-done:
				return false
			default:
				return true
			}
		}
		select {
		case <-hangup:
		case <-done:
			return false
		}
	}
}

// relay copies in both directions until both have ended. The end of one is
// passed on and leaves the other open; an error resets both connections before
// relay returns, because the app would take an orderly close for the end.
func (t *Tunnel) relay(app *appConn, proxy *net.TCPConn, reset func()) {
	upDone, downDone := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(upDone)
		if copyStream(proxy, app, &t.Stats.Up, &t.Stats.Uploaded) != nil {
			reset()
			return
		}
		proxy.CloseWrite()
		if app.lostBefore(downDone) {
			reset()
		}
	}()
	err := copyStream(app, window.Follow(proxy), &t.Stats.Down)
	close(downDone)
	if err != nil {
		reset()
	} else {
		app.CloseWrite()
	}
	<-upDone
}

// copyStream copies until the end of src. The buffer grows when there is a lot
// to copy.
func copyStream(dst io.Writer, src io.Reader, counts ...*atomic.Uint64) error {
	buf := make([]byte, smallBuffer)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			for _, count := range counts {
				count.Add(uint64(n))
			}
			if _, err := dst.Write(buf[:n]); err != nil {
				return err
			}
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if n == len(buf) && n < largeBuffer {
			buf = make([]byte, largeBuffer)
		}
	}
}
