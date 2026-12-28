// Command phone plays an iPhone that connects to a tablet by itself. It takes
// the text of the QR code on the tablet and an address where the tablet listens.
package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net"
	"net/netip"
	"syscall"
	"time"

	"hiddenlink/engine/internal/fakephone"
)

func main() {
	code := flag.String("tablet", "", "what the QR code on the tablet says")
	addr := flag.String("connect", "", "where the tablet listens")
	spare := flag.Int("spare", 16, "connections to keep open for the tablet")
	flag.Parse()
	tablet, err := fakephone.ParseTablet(*code)
	if err != nil {
		log.Fatal(err)
	}
	tablet.Addr = *addr

	phone := &fakephone.Phone{Dial: func(target netip.AddrPort) (net.Conn, error) {
		log.Print("connects to ", target)
		conn, err := net.DialTimeout("tcp", target.String(), 10*time.Second)
		if errors.Is(err, syscall.ECONNREFUSED) {
			err = fakephone.Refusal(5)
		}
		return conn, err
	}}
	phone.SetListenPacket(func() (net.PacketConn, error) { return net.ListenPacket("udp", ":0") })
	phone.Keep(context.Background(), tablet, *spare)
}
