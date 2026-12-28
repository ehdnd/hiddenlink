// Package faketablet plays the apps of the tablet in tests: sockets on a
// network stack of their own, at the other end of the tun device.
package faketablet

import (
	"context"
	"net/netip"
	"time"

	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/fdbased"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

const nic = 1

// Addr is the tablet's address inside the VPN.
var Addr = netip.MustParseAddr("172.19.0.1")

type Tablet struct {
	stack *stack.Stack
	fd    int
}

// New returns a tablet and the descriptor of its tun device for the engine. It
// is one end of a socket pair, as another app may hand it over, too. So the
// engine must only read and write, and not use ioctls that a tun device knows.
func New(mtu uint32) (t *Tablet, tun int, err error) {
	pair, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_SEQPACKET|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, -1, err
	}
	for _, fd := range pair {
		// Without enough room, bursts lose packets and tests become slow.
		if unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_SNDBUFFORCE, 16<<20) != nil {
			unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_SNDBUF, 16<<20)
		}
	}
	t = &Tablet{fd: pair[0]}
	t.stack = stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	// Connections of apps that are gone are soon forgotten. Linux takes a minute.
	forget := tcpip.TCPLingerTimeoutOption(200 * time.Millisecond)
	t.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &forget)
	device, err := fdbased.New(&fdbased.Options{FDs: []int{t.fd}, MTU: mtu})
	if err != nil {
		return nil, -1, err
	}
	t.stack.CreateNIC(nic, device)
	t.stack.AddProtocolAddress(nic, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4(Addr.As4()), PrefixLen: 30},
	}, stack.AddressProperties{})
	t.stack.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: nic}})
	return t, pair[1], nil
}

// KillApps resets all connections. New ones are not possible any more.
func (t *Tablet) KillApps() { t.stack.Close() }

// Close ends the apps and the tun device.
func (t *Tablet) Close() {
	t.stack.Destroy()
	unix.Close(t.fd)
}

// DialTCP opens a connection from an app.
func (t *Tablet) DialTCP(ctx context.Context, to netip.AddrPort) (*gonet.TCPConn, error) {
	return gonet.DialContextTCP(ctx, t.stack, full(to), ipv4.ProtocolNumber)
}

// ListenUDP opens an app's socket that can talk to any address.
func (t *Tablet) ListenUDP() (*gonet.UDPConn, error) {
	return gonet.DialUDP(t.stack, &tcpip.FullAddress{NIC: nic, Addr: tcpip.AddrFrom4(Addr.As4())}, nil, ipv4.ProtocolNumber)
}

// DialUDP opens an app's socket that talks to one address and hears about
// unreachable ports.
func (t *Tablet) DialUDP(to netip.AddrPort) (*gonet.UDPConn, error) {
	remote := full(to)
	return gonet.DialUDP(t.stack, nil, &remote, ipv4.ProtocolNumber)
}

func full(a netip.AddrPort) tcpip.FullAddress {
	return tcpip.FullAddress{NIC: nic, Addr: tcpip.AddrFrom4(a.Addr().As4()), Port: a.Port()}
}
