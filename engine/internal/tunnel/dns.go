package tunnel

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"slices"
	"sync"
	"time"

	"hiddenlink/engine/internal/dns"
	"hiddenlink/engine/internal/link"
	"hiddenlink/engine/internal/socks"
)

const (
	dnsPort        = 53
	maxQueries     = 256
	dnsIdleTimeout = 10 * time.Second

	queryTimeout = 4500 * time.Millisecond // Android asks again after 5 s
	udpTimeout   = 1200 * time.Millisecond // for each DNS server
	udpServers   = 2                       // to ask over UDP, which leaves time for TCP

	tolerated    = 2               // times in a row that the first DNS server may leave the answer to another
	detourLength = 5 * time.Minute // until the first one gets another chance
)

var errNoAnswer = errors.New("no answer over UDP")

// handleQuery answers a query that came to our DNS server over UDP.
func (t *Tunnel) handleQuery(app, server netip.AddrPort, query []byte) {
	if !dns.IsQuery(query) || !t.enter() {
		return
	}
	select {
	case t.queries <- struct{}{}:
	default:
		t.wg.Done()
		return // the app will ask again
	}
	go func() {
		defer t.wg.Done()
		defer func() { <-t.queries }()
		answer := t.resolver.resolve(t.ctx, query, true)
		t.writeUDP(server, app, dns.Fit(answer, query))
	}()
}

// serveDNS answers the queries on a TCP connection to our DNS server.
func (t *Tunnel) serveDNS(app *appConn) {
	stop := context.AfterFunc(t.ctx, app.endpoint.Abort)
	defer stop()
	for {
		app.SetDeadline(time.Now().Add(dnsIdleTimeout))
		query, err := dns.ReadMessage(app)
		if err != nil || !dns.IsQuery(query) {
			return
		}
		if dns.WriteMessage(app, t.resolver.resolve(t.ctx, query, false)) != nil {
			return
		}
	}
}

// resolver forwards queries to the DNS servers behind the proxy.
type resolver struct {
	link  Link
	stats *Stats

	mu     sync.Mutex
	mux    *mux // for queries over UDP; nil until the first one
	detour detour
}

// detour asks another DNS server first while the one that the user put first
// answers nothing. Some carriers do that to a well-known one, and every query
// would wait for it. The order of the user counts again as soon as the detour
// gives no useful answer, after a while, and when the list changes.
type detour struct {
	mu      sync.Mutex
	servers []netip.AddrPort // the list that the rest is about
	misses  int              // how often in a row the first one left the answer to another
	server  netip.AddrPort   // valid during a detour
	end     time.Time
}

// order returns the servers in the order to ask them.
func (d *detour) order(servers []netip.AddrPort) []netip.AddrPort {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !slices.Equal(d.servers, servers) {
		d.servers, d.misses, d.server = servers, 0, netip.AddrPort{}
	}
	if d.server.IsValid() && !time.Now().Before(d.end) {
		d.server = netip.AddrPort{}
		d.misses = tolerated - 1 // one more is enough to go on
	}
	i := slices.Index(servers, d.server)
	if i <= 0 {
		return servers
	}
	return slices.Concat(servers[i:i+1], servers[:i], servers[i+1:])
}

// learn takes note of who answered a query for which the servers were asked in
// the given order.
func (d *detour) learn(asked []netip.AddrPort, from netip.AddrPort, answer []byte) {
	d.mu.Lock()
	defer d.mu.Unlock()
	useful := dns.IsUseful(answer)
	switch {
	case len(d.servers) == 0 || !slices.Contains(d.servers, from):
		// about an older list
	case d.server.IsValid():
		if asked[0] == d.server && (from != d.server || !useful) {
			d.server, d.misses = netip.AddrPort{}, 0
		}
	case asked[0] != d.servers[0]:
		// about a detour that is over
	case from == asked[0]:
		d.misses = 0
	case useful:
		if d.misses++; d.misses >= tolerated {
			d.server, d.end = from, time.Now().Add(detourLength)
		}
	}
}

// resolve always returns an answer, if only the one that there was a failure.
func (r *resolver) resolve(ctx context.Context, query []byte, overUDP bool) []byte {
	ctx, cancel := context.WithTimeout(ctx, queryTimeout)
	defer cancel()
	path, err := r.link.Wait(ctx)
	if err != nil {
		return dns.ServFail(query)
	}
	overUDP = overUDP && (path.UDP == socks.UDPOverTCP || path.UDP == socks.UDPAssociate)
	r.stats.Up.Add(uint64(len(query)))
	if overUDP {
		servers := r.detour.order(path.Resolvers)
		if answer, from, err := r.muxFor(path).ask(ctx, query, servers); err == nil {
			r.detour.learn(servers, from, answer)
			r.stats.Down.Add(uint64(len(answer)))
			return answer
		}
	}
	servers := r.detour.order(path.Resolvers)
	answer, from, err := dns.First(ctx, path.Server, servers, query)
	if err != nil {
		return dns.ServFail(query)
	}
	r.detour.learn(servers, from, answer)
	if overUDP {
		r.link.DoubtUDP()
	}
	r.stats.Down.Add(uint64(len(answer)))
	return answer
}

func (r *resolver) muxFor(path *link.Path) *mux {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.mux == nil || !r.mux.fits(path) {
		if r.mux != nil {
			r.mux.close()
		}
		r.mux = openMux(path)
	}
	return r.mux
}

func (r *resolver) close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.mux != nil {
		r.mux.close()
	}
}

// mux is one UDP socket on the far side that all queries share.
type mux struct {
	path   *link.Path
	ctx    context.Context // ends when the mux is of no use any more
	close  context.CancelFunc
	opened chan struct{}
	conn   socks.PacketConn // valid as soon as opened is closed

	sending sync.Mutex

	mu      sync.Mutex
	pending map[uint16]pendingQuery // by the ID that the DNS server sees
	answers int
}

type pendingQuery struct {
	query  []byte
	answer chan reply
}

type reply struct {
	msg  []byte
	from netip.AddrPort
}

func openMux(path *link.Path) *mux {
	m := &mux{path: path, opened: make(chan struct{}), pending: map[uint16]pendingQuery{}}
	m.ctx, m.close = context.WithCancel(path.Life)
	go m.run()
	return m
}

func (m *mux) fits(path *link.Path) bool {
	return m.ctx.Err() == nil && m.path.Server == path.Server && m.path.UDP == path.UDP &&
		slices.Equal(m.path.Resolvers, path.Resolvers) && !m.isStuck()
}

// isStuck reports whether the system is going to hold back a query for so long
// that the answer comes too late.
func (m *mux) isStuck() bool {
	select {
	case <-m.opened:
		return m.conn.Pause() > udpTimeout
	default:
		return false
	}
}

func (m *mux) run() {
	defer m.close()
	conn, err := m.path.Server.OpenPacketConn(m.ctx, m.path.UDP, m.path.Resolvers[0])
	if err != nil {
		return
	}
	defer conn.Close()
	stop := context.AfterFunc(m.ctx, func() { conn.Close() })
	defer stop()
	m.conn = conn
	close(m.opened)
	for {
		msg, from, err := conn.Receive()
		if err != nil {
			return
		}
		if slices.Contains(m.path.Resolvers, from) {
			m.deliver(msg, from)
		}
	}
}

func (m *mux) deliver(msg []byte, from netip.AddrPort) {
	if len(msg) < 2 {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	id := binary.BigEndian.Uint16(msg)
	if p, ok := m.pending[id]; ok && dns.Answers(msg, p.query) {
		delete(m.pending, id)
		m.answers++
		p.answer <- reply{bytes.Clone(msg), from}
	}
}

// ask sends the query to one DNS server after the other. An answer from the
// first one still counts while it waits for the second.
func (m *mux) ask(ctx context.Context, query []byte, servers []netip.AddrPort) ([]byte, netip.AddrPort, error) {
	select {
	case <-m.opened:
	case <-time.After(udpTimeout):
		return nil, netip.AddrPort{}, errNoAnswer
	case <-m.ctx.Done():
		return nil, netip.AddrPort{}, errNoAnswer
	case <-ctx.Done():
		return nil, netip.AddrPort{}, ctx.Err()
	}
	renamed, answer, answersBefore := m.register(query)
	defer m.forget(renamed)
	for _, server := range servers[:min(len(servers), udpServers)] {
		if err := m.send(renamed, server); err != nil {
			return nil, netip.AddrPort{}, err
		}
		select {
		case r := <-answer:
			copy(r.msg, query[:2]) // the ID that the app knows
			return r.msg, r.from, nil
		case <-time.After(udpTimeout):
		case <-m.ctx.Done():
			return nil, netip.AddrPort{}, errNoAnswer
		case <-ctx.Done():
			return nil, netip.AddrPort{}, ctx.Err()
		}
	}
	if m.answered() == answersBefore {
		m.close() // it seems to be dead; the next query opens a new one
	}
	return nil, netip.AddrPort{}, errNoAnswer
}

func (m *mux) answered() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.answers
}

// register returns a copy of the query with an ID of its own, and the channel
// for its answer.
func (m *mux) register(query []byte) (renamed []byte, answer <-chan reply, answersBefore int) {
	p := pendingQuery{bytes.Clone(query), make(chan reply, 1)}
	m.mu.Lock()
	defer m.mu.Unlock()
	for {
		id := dns.NewID()
		if _, taken := m.pending[id]; !taken {
			binary.BigEndian.PutUint16(p.query, id)
			m.pending[id] = p
			return p.query, p.answer, m.answers
		}
	}
}

func (m *mux) forget(renamed []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	delete(m.pending, binary.BigEndian.Uint16(renamed))
}

func (m *mux) send(msg []byte, to netip.AddrPort) error {
	m.sending.Lock()
	defer m.sending.Unlock()
	stuck := time.AfterFunc(udpTimeout, m.close)
	defer stuck.Stop()
	err := m.conn.Send(msg, to)
	if err != nil {
		m.close()
	}
	return err
}
