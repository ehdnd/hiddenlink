// Package tunnel runs a network stack on the tun device and carries every flow
// of the apps through the link.
package tunnel

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/fdbased"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"

	"hiddenlink/engine/internal/link"
)

const (
	nic = 1

	// The other end of these connections is on the same device, so the buffers
	// only have to cover scheduling delays.
	defaultBuffer = 128 << 10
	maxBuffer     = 512 << 10

	timeWait = 5 * time.Second // apps come and go quickly; do not collect dead connections
)

// Link is the part of *link.Manager that the tunnel needs.
type Link interface {
	Current() *link.Path
	Wait(ctx context.Context) (*link.Path, error)
	DoubtUDP()
}

// Stats counts over all tunnels of the process.
type Stats struct {
	Up, Down atomic.Uint64 // payload bytes
	Uploaded atomic.Uint64 // the part of Up that went into TCP connections
	TCP, UDP atomic.Int64  // open flows
}

type Config struct {
	FD     int               // of the tun device; the tunnel closes it
	MTU    uint32            // of the tun device
	DNS    func() netip.Addr // where the apps find their DNS server
	Link   Link
	Stats  *Stats
	Broken func(error) // is called if the tun device stops working
}

type Tunnel struct {
	Config
	stack    *stack.Stack
	resolver resolver

	ctx    context.Context // ends when the tunnel closes
	cancel context.CancelFunc
	wg     sync.WaitGroup // everything that uses the stack

	flows   chan struct{} // limits TCP flows
	queries chan struct{} // limits DNS queries over UDP
	queued  atomic.Int64  // bytes waiting in UDP sessions

	mu       sync.Mutex
	closed   bool
	sessions map[netip.AddrPort]*session // UDP, by the app's socket
	proxies  map[*net.TCPConn]struct{}   // to the phone, one for every TCP connection of an app
	probes   int                         // how many times Probe was called
}

// Start takes over the tun device, even if it returns an error.
func Start(c Config) (*Tunnel, error) {
	t := &Tunnel{
		Config:   c,
		resolver: resolver{link: c.Link, stats: c.Stats},
		flows:    make(chan struct{}, maxFlows),
		queries:  make(chan struct{}, maxQueries),
		sessions: map[netip.AddrPort]*session{},
		proxies:  map[*net.TCPConn]struct{}{},
	}
	t.ctx, t.cancel = context.WithCancel(context.Background())
	if err := t.startStack(); err != nil {
		t.Close()
		return nil, err
	}
	return t, nil
}

func (t *Tunnel) startStack() error {
	t.stack = stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	for _, option := range []tcpip.SettableTransportProtocolOption{
		ptr(tcpip.TCPSACKEnabled(true)),
		ptr(tcpip.TCPModerateReceiveBufferOption(true)),
		// What waits here seems done to the app, so this buffer does not grow.
		&tcpip.TCPReceiveBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: defaultBuffer, Max: defaultBuffer},
		&tcpip.TCPSendBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: defaultBuffer, Max: maxBuffer},
		ptr(tcpip.TCPTimeWaitTimeoutOption(timeWait)),
	} {
		if err := t.stack.SetTransportProtocolOption(tcp.ProtocolNumber, option); err != nil {
			return fmt.Errorf("TCP option %T: %v", option, err)
		}
	}
	forwarder := tcp.NewForwarder(t.stack, defaultBuffer, maxFlows, t.serveTCP)
	t.stack.SetTransportProtocolHandler(tcp.ProtocolNumber, forwarder.HandlePacket)
	t.stack.SetTransportProtocolHandler(udp.ProtocolNumber, t.handleUDP)
	t.stack.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: nic}})

	device, err := fdbased.New(&fdbased.Options{
		FDs:               []int{t.FD},
		MTU:               t.MTU,
		RXChecksumOffload: true, // the packets come straight from the kernel
		ClosedFunc:        t.deviceClosed,
	})
	if err != nil {
		return err
	}
	if err := t.stack.CreateNIC(nic, device); err != nil { // starts to read packets
		return asError(err)
	}
	// Accept packets to every address and answer from every address.
	return errors.Join(
		asError(t.stack.SetPromiscuousMode(nic, true)),
		asError(t.stack.SetSpoofing(nic, true)),
	)
}

func ptr[T any](v T) *T { return &v }

func asError(err tcpip.Error) error {
	if err == nil {
		return nil
	}
	return errors.New(err.String())
}

// deviceClosed is called when the read loop ends, for whatever reason.
func (t *Tunnel) deviceClosed(err tcpip.Error) {
	if t.ctx.Err() == nil {
		t.Broken(asError(err))
	}
}

// Close resets all flows, stops the stack and closes the tun device.
func (t *Tunnel) Close() {
	t.mu.Lock()
	t.closed = true
	t.mu.Unlock()
	t.cancel()

	done := make(chan struct{})
	go func() {
		t.wg.Wait()
		close(done)
	}()
	for waiting := true; waiting; {
		t.stack.Close() // resets connections, and those that got in after the last time
		select {
		case <-done:
			waiting = false
		case <-time.After(10 * time.Millisecond):
		}
	}
	t.resolver.close()
	t.stack.Wait()
	unix.Close(t.FD)
}

// enter registers a goroutine that uses the stack, unless the tunnel is closed.
// The goroutine has to call t.wg.Done.
func (t *Tunnel) enter() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return false
	}
	t.wg.Add(1)
	return true
}

func addrPort(addr tcpip.Address, port uint16) netip.AddrPort {
	return netip.AddrPortFrom(netip.AddrFrom4(addr.As4()), port)
}

// routable reports whether an address can be on the internet at all.
func routable(addr netip.Addr) bool {
	first := addr.As4()[0]
	return addr.IsGlobalUnicast() && first != 0 && first < 240
}
