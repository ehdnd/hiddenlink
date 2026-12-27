// Command engine carries the internet traffic of a tablet to an iPhone. The app
// on the tablet starts it and talks to it over a unix socket.
//
// With adb-pair or adb-shell as its first argument it instead talks to the
// tablet's own wireless debugging, see package adb.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"runtime/debug"
	"strings"

	"gvisor.dev/gvisor/pkg/log"

	"hiddenlink/engine/internal/adb"
	"hiddenlink/engine/internal/control"
)

// memoryLimit is where the garbage collector starts to work harder.
const memoryLimit = 128 << 20

func main() {
	if len(os.Args) > 1 && strings.HasPrefix(os.Args[1], "adb-") {
		os.Exit(adb.Command(context.Background(), os.Args[1:], os.Stdout))
	}
	name := flag.String("sock", "", "name of the abstract unix socket on which the app listens")
	flag.Parse()
	debug.SetMemoryLimit(memoryLimit)
	log.SetTarget(&log.MultiEmitter{}) // discards what the network stack says about single packets

	conn, err := control.Dial(*name)
	if err == nil {
		err = newEngine(conn).run()
		conn.Close()
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "engine:", err)
		os.Exit(1)
	}
}
