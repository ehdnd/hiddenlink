// Package link finds the iPhone, keeps an eye on it and tells the rest of the
// engine how to get through it.
package link

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"sync"
	"time"

	"hiddenlink/engine/internal/socks"
)

const (
	checkInterval    = 10 * time.Second // between looks at a server that works
	offlineInterval  = 5 * time.Second  // between internet probes while it has no internet
	recheckInterval  = time.Second      // after a failed check, or when traffic fails
	internetInterval = 60 * time.Second // without any sign that the internet works
	learnInterval    = 60 * time.Second // between attempts to get UDP or pipelining to work
	doubtInterval    = 10 * time.Second // between UDP probes that traffic asks for

	busyUplink = 16 << 10 // so many bytes go up during a probe when it had to wait behind them

	graceTime = 60 * time.Second // until the connections through a lost server are given up
)

// State of the link, in the words of the control protocol.
type State string

const (
	Idle       State = "idle"        // nothing to search
	Searching  State = "searching"   // no server found yet, or it was lost
	AuthFailed State = "auth_failed" // a server is there, but the code is missing or wrong
	NoInternet State = "no_internet" // the server lets us in, but nothing beyond it is reachable
	Up         State = "up"
)

// Why says what keeps us from finding a server, in the words of the control
// protocol. It is empty while there is nothing to say.
type Why string

const (
	Refused Why = "refused" // a host is there, but nothing listens on the port
	Silent  Why = "silent"  // something listens, but does not answer or does not speak SOCKS5
	Closed  Why = "closed"  // something listens, but ends every connection at once
	Blocked Why = "blocked" // it ends them once it has the code, as after too many wrong ones
)

// Status is what the app gets to see.
type Status struct {
	State State
	Addr  netip.AddrPort // of the server, if there is one
	UDP   socks.UDPMode
	RTT   time.Duration
	Why   Why    // only while Searching
	Msg   string // a hint about what is wrong, for the log
}

// Config says how to find and use the server.
type Config struct {
	Port      uint16
	User      string
	Pass      string
	Resolvers []netip.AddrPort
	Fixed     netip.AddrPort // if valid, the only place to look
}

// Path is the way to the internet while the link is up. It never changes; the
// manager hands out a new one instead.
type Path struct {
	Server    *socks.Server
	UDP       socks.UDPMode
	Resolvers []netip.AddrPort
	Life      context.Context // ends when connections through Server are beyond hope
}

// Options connect a Manager to the rest of the engine.
type Options struct {
	Dialer   socks.Dialer
	Received func() uint64 // how many bytes have arrived through the server so far
	Uploaded func() uint64 // how many bytes TCP connections have sent through it so far
	Report   func(Status)  // is called for every change
	Returned func()        // is called when the server answers and may have been away; it may have dropped connections
	Log      func(level, format string, args ...any)
}

// Manager is a state machine that runs in the goroutine of Run. All other
// methods may be called from anywhere at any time.
type Manager struct {
	Options

	// Traffic raises doubts that make Run check at once.
	serverDoubt   chan struct{}
	internetDoubt chan struct{}
	udpDoubt      chan struct{}

	status Status // reported last

	mu       sync.Mutex
	config   Config
	nets     []netip.Prefix
	outdated context.CancelFunc // ends the context of the input that Run works with
	path     *Path
	changed  chan struct{} // closed when path changes
}

func NewManager(o Options) *Manager {
	return &Manager{
		Options:       o,
		serverDoubt:   make(chan struct{}, 1),
		internetDoubt: make(chan struct{}, 1),
		udpDoubt:      make(chan struct{}, 1),
		outdated:      func() {},
		changed:       make(chan struct{}),
	}
}

// Configure replaces the configuration. A search starts over, even if nothing
// is different, so that the app always hears whether a code is right.
func (m *Manager) Configure(c Config) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.config = c
	m.outdated()
}

// SetNets replaces the networks to search. The address of each prefix is our own.
func (m *Manager) SetNets(nets []netip.Prefix) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !slices.Equal(nets, m.nets) {
		m.nets = nets
		m.outdated()
	}
}

// Current returns the path to the internet, or nil if the link is not up.
func (m *Manager) Current() *Path {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.path
}

// Wait returns the path to the internet as soon as the link is up.
func (m *Manager) Wait(ctx context.Context) (*Path, error) {
	for {
		m.mu.Lock()
		path, changed := m.path, m.changed
		m.mu.Unlock()
		if path != nil {
			return path, nil
		}
		select {
		case <-changed:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

// DoubtUDP is for traffic that sees datagrams vanish while TCP works.
func (m *Manager) DoubtUDP() { raise(m.udpDoubt) }

// doubt is told about requests that failed because of the server.
func (m *Manager) doubt(err error) {
	if err == socks.NetworkUnreachable {
		raise(m.internetDoubt)
	} else {
		raise(m.serverDoubt)
	}
}

func raise(doubt chan struct{}) {
	select {
	case doubt <- struct{}{}:
	default:
	}
}

func settle(doubt chan struct{}) {
	select {
	case <-doubt:
	default:
	}
}

// input is what the app told us, as of one moment.
type input struct {
	Config
	nets []netip.Prefix
	ctx  context.Context // ends when there is newer input
}

func (m *Manager) newest(ctx context.Context) input {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.outdated()
	ctx, m.outdated = context.WithCancel(ctx)
	return input{m.config, m.nets, ctx}
}

// session is a server that let us in.
type session struct {
	server *socks.Server
	life   context.Context
	end    context.CancelFunc
	expiry *time.Timer // set when the server is lost; ends life after the grace time

	online   bool // the last internet probe succeeded
	rtt      time.Duration
	proven   time.Time // when the internet last worked for certain
	received uint64    // Options.Received at the last check
	checked  time.Time
	probed   time.Time

	udp           socks.UDPMode
	udpTried      time.Time
	udpDoubted    bool
	pipelineTried time.Time
}

// Run searches and watches until ctx ends.
func (m *Manager) Run(ctx context.Context) {
	var s *session // the server we use, or used last
	defer func() {
		m.announce(Status{State: Idle}, nil)
		if s != nil {
			s.end()
		}
	}()
	var last netip.AddrPort
	for ctx.Err() == nil {
		in := m.newest(ctx)
		if s != nil && !in.allows(s.server.Addr) {
			s.end()
			s = nil
		}
		if s != nil && s.expiry == nil && s.server.User == in.User && s.server.Pass == in.Pass {
			m.watch(in, s)
			continue
		}
		if !in.Fixed.IsValid() && (len(in.nets) == 0 || in.Port == 0) { // we have not been told where to look yet
			m.announce(Status{State: Idle}, nil)
			<-in.ctx.Done()
			continue
		}
		server := m.search(in, last)
		if server == nil {
			continue
		}
		server.Failed = m.doubt
		found := &session{server: server, received: m.Received()}
		if s != nil && server.Addr == last && (s.expiry == nil || s.expiry.Stop()) {
			found.life, found.end = s.life, s.end // its old connections may still work
			if s.expiry != nil {
				m.Returned()
			}
		} else {
			if s != nil {
				s.end()
			}
			found.life, found.end = context.WithCancel(ctx)
		}
		s, last = found, server.Addr
	}
}

// announce makes a state known. The path is nil unless the link is up.
func (m *Manager) announce(status Status, path *Path) {
	m.mu.Lock()
	m.path = path
	close(m.changed)
	m.changed = make(chan struct{})
	m.mu.Unlock()
	if status != m.status {
		m.status = status
		m.Report(status)
	}
}

func (m *Manager) announceUp(in input, s *session) {
	m.announce(
		Status{State: Up, Addr: s.server.Addr, UDP: s.udp, RTT: s.rtt},
		&Path{Server: s.server, UDP: s.udp, Resolvers: in.Resolvers, Life: s.life},
	)
}

// watch checks the server now and then until it is lost or there is new input.
func (m *Manager) watch(in input, s *session) {
	ctx, cancel := context.WithCancel(in.ctx)
	defer cancel()

	s.online = s.online && len(in.Resolvers) > 0
	if s.online {
		m.announceUp(in, s) // the resolvers may have changed
	}
	s.udpTried, s.pipelineTried = time.Time{}, time.Time{} // new input cuts probes short
	udpModes := make(chan socks.UDPMode, 1)

	var due time.Time
	check := time.NewTimer(0)
	defer check.Stop()
	advance := func(t time.Time) {
		if t.Before(due) {
			due = t
			check.Reset(time.Until(due))
		}
	}

	serverDoubted, internetDoubted, misses := false, false, 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.serverDoubt:
			serverDoubted = true
			advance(s.checked.Add(recheckInterval))
		case <-m.internetDoubt:
			internetDoubted = true
			advance(s.probed.Add(offlineInterval))
		case <-m.udpDoubt:
			s.udpDoubted = true
		case mode := <-udpModes:
			if mode != s.udp {
				s.udp = mode
				m.Log("info", "UDP through the server: %s", mode)
				if s.online {
					m.announceUp(in, s)
				}
			}
		case <-check.C:
			err := m.check(ctx, in, s, serverDoubted, internetDoubted)
			if ctx.Err() != nil {
				return
			}
			if err != nil && (serverDoubted || misses > 0 || errors.Is(err, socks.ErrAuth)) {
				m.Log("warn", "lost the server: %v", err)
				s.expiry = time.AfterFunc(graceTime, s.end)
				return
			}
			interval := checkInterval
			if err != nil {
				misses++
				interval = recheckInterval
			} else {
				if serverDoubted || misses > 0 {
					m.Returned()
				}
				misses = 0
				if !s.online {
					interval = offlineInterval
				}
			}
			serverDoubted, internetDoubted = false, false
			due = time.Now().Add(interval)
			check.Reset(interval)
		}
		if s.online {
			m.learn(ctx, in, s, udpModes)
		}
	}
}

// check finds out how the server is. An error means that it does not answer or
// does not let us in.
func (m *Manager) check(ctx context.Context, in input, s *session, serverDoubted, internetDoubted bool) error {
	defer func() { s.checked = time.Now() }()
	received := m.Received()
	busy := received != s.received
	s.received = received
	if serverDoubted {
		if err := m.login(ctx, s); err != nil {
			return err
		}
	}
	switch {
	case !s.online || internetDoubted:
		return m.probe(ctx, in, s)
	case serverDoubted:
		return nil
	case busy:
		s.proven = time.Now()
		return nil
	case time.Since(s.proven) < internetInterval:
		return m.login(ctx, s)
	default:
		return m.probe(ctx, in, s)
	}
}

// login checks that the server still lets us in. On a weak link the answer may
// wait behind the data of other connections for too long, but then that data
// shows that the server is there.
func (m *Manager) login(ctx context.Context, s *session) error {
	received := m.Received()
	err := s.server.Login(ctx, knownTimeout)
	settle(m.serverDoubt)
	if m.Received() != received && !errors.Is(err, socks.ErrAuth) {
		return nil
	}
	return err
}

// probe checks whether the internet can be reached.
func (m *Manager) probe(ctx context.Context, in input, s *session) error {
	received, uploaded := m.Received(), m.Uploaded()
	rtt, err := probeInternet(ctx, s.server, in.Resolvers)
	s.probed = time.Now()
	settle(m.internetDoubt)
	if err == nil {
		settle(m.serverDoubt)
		s.online, s.rtt, s.proven = true, rtt, s.probed
		m.announceUp(in, s)
		return nil
	}
	if err := m.login(ctx, s); err != nil {
		return err
	}
	if s.online && !errors.Is(err, socks.NetworkUnreachable) {
		m.Returned()
		if m.Received() != received || m.Uploaded()-uploaded >= busyUplink {
			return nil // the probe waits behind other data on a weak link
		}
	}
	s.online = false
	m.announce(Status{State: NoInternet, Addr: s.server.Addr, Msg: explain(err)}, nil)
	return nil
}

// learn starts the probes that are due. They can take seconds, so they run next
// to the checks.
func (m *Manager) learn(ctx context.Context, in input, s *session, udpModes chan<- socks.UDPMode) {
	server := s.server
	works := s.udp == socks.UDPOverTCP || s.udp == socks.UDPAssociate
	since := time.Since(s.udpTried)
	if !works && since >= learnInterval || s.udpDoubted && since >= doubtInterval {
		s.udpTried = time.Now()
		s.udpDoubted = false
		go func() {
			mode := probeUDP(ctx, server, in.Resolvers)
			select {
			case udpModes <- mode:
			case <-ctx.Done():
			}
		}()
	}
	if !server.Pipelined() && time.Since(s.pipelineTried) >= learnInterval {
		s.pipelineTried = time.Now()
		go func() {
			if canPipeline(ctx, server, in.Resolvers) {
				server.SetPipelined()
			}
		}()
	}
}
