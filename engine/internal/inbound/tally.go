package inbound

import (
	"errors"
	"fmt"
	"net"
	"strings"
	"time"
)

// tally counts what has happened to the connections since the last line about them.
type tally struct {
	arrived int
	used    int
	dropped int           // the phone was gone, or there were too many
	missed  int           // nobody came before the one who waited gave up
	refused int           // strangers, or a phone with an old code
	refusal string        // what was wrong with the last of them
	wait    time.Duration // the longest that somebody waited with success
}

func (l *Listener) note(change func(*tally)) {
	l.mu.Lock()
	defer l.mu.Unlock()
	change(&l.news)
}

// report writes into the log how the supply of connections keeps up.
func (l *Listener) report() {
	tick := time.NewTicker(logInterval)
	defer tick.Stop()
	for {
		select {
		case <-tick.C:
		case <-l.done:
			return
		}
		l.mu.Lock()
		news, spare := l.news, len(l.spare)
		l.news = tally{}
		l.mu.Unlock()
		if news != (tally{}) {
			l.config.Log("info", "connections from the phone: %d spare%v", spare, news)
		}
	}
}

func (t tally) String() string {
	var b strings.Builder
	for _, part := range []struct {
		count int
		name  string
	}{{t.arrived, "new"}, {t.used, "used"}, {t.dropped, "dropped"}, {t.missed, "missed"}, {t.refused, "refused"}} {
		if part.count > 0 {
			fmt.Fprintf(&b, ", %d %s", part.count, part.name)
		}
	}
	if t.refused > 0 {
		fmt.Fprintf(&b, " (%s)", t.refusal)
	}
	if t.used > 0 {
		fmt.Fprintf(&b, ", longest wait %d ms", t.wait.Milliseconds())
	}
	return b.String()
}

// describe leaves out the addresses, which are nobody's business in a log.
func describe(err error) string {
	var op *net.OpError
	if errors.As(err, &op) && op.Addr != nil {
		err = op.Err
	}
	return err.Error()
}
