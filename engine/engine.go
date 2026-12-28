package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"hiddenlink/engine/internal/control"
	"hiddenlink/engine/internal/inbound"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/tunnel"
)

const (
	defaultPort = 7890
	defaultUser = "tab"

	maxResolvers  = 4
	maxCredential = 255 // SOCKS5 has one byte for the length

	minMTU = 1280
	maxMTU = 65535

	minSecret = 16
)

var (
	defaultDNS     = netip.MustParseAddr("172.19.0.2")
	errShortSecret = errors.New("the secret is too short")
)

// message is anything that the app sends. T says which of the fields matter.
type message struct {
	T string `json:"t"`

	// config
	Port  uint16   `json:"port"`
	User  string   `json:"user"`
	Pass  string   `json:"pass"`
	DNS   []string `json:"dns"`
	DNSIP string   `json:"dns_ip"`
	Addr  string   `json:"addr"`

	// nets
	Nets []struct {
		Addr   string `json:"addr"`
		Prefix int    `json:"prefix"`
	} `json:"nets"`

	// tun
	MTU uint32 `json:"mtu"`

	// listen, together with Port
	Key    []byte `json:"key"`    // PKCS #8
	Secret []byte `json:"secret"` // what the phone has to say
}

// engine follows the orders of the app.
type engine struct {
	conn    *control.Conn
	out     *outbox
	manager *link.Manager
	config  link.Config
	inbound *inbound.Listener // nil as long as we connect to the phone and not the other way round
	stats   tunnel.Stats
	dnsIP   atomic.Pointer[netip.Addr] // where the apps of the tablet find their DNS server
	tunnel  *tunnel.Tunnel             // nil while there is no tun device
}

func newEngine(conn *control.Conn) *engine {
	e := &engine{conn: conn}
	e.out = newOutbox(conn, &e.stats)
	e.manager = link.NewManager(link.Options{
		Dialer:   newDialer(),
		Received: e.stats.Down.Load,
		Uploaded: e.stats.Uploaded.Load,
		Report:   e.out.state,
		Log:      e.out.log,
	})
	e.dnsIP.Store(&defaultDNS)
	return e
}

// unsentLimit keeps uploads out of the send buffer of a connection to the phone.
// There they would seem done to the apps long before a weak uplink has carried
// them, and the apps lose their patience with the answer.
const unsentLimit = 128 << 10

func limitUnsent(_, _ string, c syscall.RawConn) error {
	return c.Control(func(fd uintptr) {
		unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_NOTSENT_LOWAT, unsentLimit)
	})
}

// newDialer checks idle connections, because a phone that was restarted knows
// nothing of them, and the apps wait for messages that never come.
func newDialer() *net.Dialer {
	return &net.Dialer{
		KeepAliveConfig: net.KeepAliveConfig{
			Enable: true, Idle: 2 * time.Minute, Interval: 15 * time.Second, Count: 4,
		},
		Control: limitUnsent,
	}
}

// newListenConfig checks idle connections more often, because an app that wants
// to use one would have to wait before it learns that it is dead. What Control
// does to the listening socket holds for the connections as well, but not with
// Multipath TCP, which Go would choose on its own.
func newListenConfig() net.ListenConfig {
	config := net.ListenConfig{
		KeepAliveConfig: net.KeepAliveConfig{
			Enable: true, Idle: 30 * time.Second, Interval: 5 * time.Second, Count: 3,
		},
		Control: limitUnsent,
	}
	config.SetMultipathTCP(false)
	return config
}

// run works until the app says so or closes the connection.
func (e *engine) run() error {
	if err := e.conn.Write(hello); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go e.out.run(ctx)
	go e.manager.Run(ctx)
	defer e.stopListening()
	defer e.stopTunnel()
	for {
		line, err := e.conn.ReadLine()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		var msg message
		if json.Unmarshal(line, &msg) != nil {
			e.out.log("warn", "ignored a malformed message") // the error could quote the code
			continue
		}
		switch msg.T {
		case "config":
			e.configure(&msg)
		case "nets":
			e.setNets(&msg)
		case "listen":
			e.listen(&msg)
		case "tun":
			e.startTunnel(msg.MTU)
		case "untun":
			e.stopTunnel()
		case "quit":
			return nil
		}
	}
}

func (e *engine) configure(msg *message) {
	config := link.Config{
		Port:    cmp.Or(msg.Port, defaultPort),
		User:    cmp.Or(msg.User, defaultUser),
		Pass:    msg.Pass,
		Inbound: e.config.Inbound,
	}
	if len(config.User) > maxCredential || len(config.Pass) > maxCredential {
		e.out.log("error", "ignored a configuration with too long credentials")
		return
	}
	for _, s := range msg.DNS {
		addr, err := netip.ParseAddr(s)
		if err != nil || len(config.Resolvers) == maxResolvers {
			e.out.log("warn", "ignored DNS server %q", s)
			continue
		}
		config.Resolvers = append(config.Resolvers, netip.AddrPortFrom(addr.Unmap(), 53))
	}
	if msg.Addr != "" {
		config.Fixed = parseFixed(msg.Addr, config.Port)
		if !config.Fixed.IsValid() {
			e.out.log("error", "ignored %q, which is not an IPv4 address", msg.Addr)
		}
	}
	if addr, err := netip.ParseAddr(msg.DNSIP); err == nil && addr.Is4() {
		e.dnsIP.Store(&addr)
	}
	e.config = config
	e.manager.Configure(config)
}

// listen makes the phone the one that connects.
func (e *engine) listen(msg *message) {
	identity, err := inbound.Identity(msg.Key)
	if err == nil && len(msg.Secret) < minSecret {
		err = errShortSecret
	}
	if err != nil {
		e.out.log("error", "cannot listen: %v", err)
		return
	}
	e.stopListening()
	l, err := inbound.Listen(inbound.Config{
		Net: newListenConfig(), Port: msg.Port, TLS: identity, Secret: msg.Secret, Log: e.out.log,
	})
	if err != nil {
		e.out.log("error", "cannot listen: %v", err)
		return
	}
	e.inbound, e.config.Inbound = l, l
	e.manager.Configure(e.config)
	e.out.listening(l.Port())
}

func (e *engine) stopListening() {
	if e.inbound != nil {
		e.inbound.Close()
	}
}

// parseFixed takes an IPv4 address with or without a port. The result is not
// valid if s is anything else, like a name that we have no way to look up.
func parseFixed(s string, port uint16) netip.AddrPort {
	server, err := netip.ParseAddrPort(s)
	if err != nil {
		host, _ := netip.ParseAddr(s)
		server = netip.AddrPortFrom(host, port)
	}
	if !server.Addr().Is4() {
		return netip.AddrPort{}
	}
	return server
}

func (e *engine) setNets(msg *message) {
	var nets []netip.Prefix
	for _, n := range msg.Nets {
		addr, _ := netip.ParseAddr(n.Addr)
		net := netip.PrefixFrom(addr, n.Prefix)
		if !net.IsValid() || !addr.Is4() {
			e.out.log("warn", "ignored network %s/%d", n.Addr, n.Prefix)
			continue
		}
		nets = append(nets, net)
	}
	e.manager.SetNets(nets)
}

func (e *engine) startTunnel(mtu uint32) {
	fd, ok := e.conn.TakeFD()
	if !ok {
		e.out.log("error", "no file descriptor came with the tun message")
		return
	}
	e.stopTunnel()
	if mtu < minMTU || mtu > maxMTU {
		unix.Close(fd)
		e.out.log("error", "cannot work with an MTU of %d", mtu)
		return
	}
	t, err := tunnel.Start(tunnel.Config{
		FD:     fd,
		MTU:    mtu,
		DNS:    func() netip.Addr { return *e.dnsIP.Load() },
		Link:   e.manager,
		Stats:  &e.stats,
		Broken: func(err error) { e.out.log("error", "the tun device stopped working: %v", err) },
	})
	if err != nil {
		e.out.log("error", "cannot use the tun device: %v", err)
		return
	}
	e.tunnel = t
	e.out.withStats.Store(true)
}

func (e *engine) stopTunnel() {
	if e.tunnel != nil {
		e.out.withStats.Store(false)
		e.tunnel.Close()
		e.tunnel = nil
	}
}
