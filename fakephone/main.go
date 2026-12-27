// Command fakephone stands in for the iPhone's experiment page on the far side of a virtual AirDrop link: it answers
// Bonjour questions for _hiddenlink._tcp, connects to a tablet that announces itself, and obeys its orders. What it sends
// to the tablet alone takes a fixed time per datagram, like a radio that never hears that a frame has arrived. The person
// at the iPhone is a signal: USR1 sends the file, USR2 closes the AirDrop window.
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

var (
	slow     = flag.Duration("slow", 0, "time per datagram of 1200 bytes to the tablet alone; half of it is there for an empty one")
	everyone = flag.Bool("everyone", false, "let the app send to everybody")
	lost     = flag.Int("lost", 0, "lose every n-th datagram to everybody")
	drop     = flag.Bool("drop", false, "hang up once, when the tablet asks for four more connections")

	tablet  atomic.Value // the address of the tablet that was entered last
	sharing atomic.Bool
)

func pattern(i uint32) byte { return byte(i*31 + i>>8) }

type order struct {
	Do, Group, Way                      string
	ID, Count, Size, Service, Port, Tag int
}

func say(c io.Writer, answer any) {
	text, _ := json.Marshal(answer)
	c.Write(append(binary.BigEndian.AppendUint32([]byte{'J'}, uint32(len(text))), text...))
}

func burst(o order, tablet *net.TCPAddr) map[string]any {
	to := &net.UDPAddr{IP: tablet.IP, Zone: tablet.Zone, Port: o.Port}
	pace := *slow/2 + *slow*time.Duration(o.Size)/2400
	if o.Service == 4 {
		pace /= 2 // one class that is clearly better
	}
	if o.Group != "" {
		if !*everyone {
			return map[string]any{"sent": 0, "full": 0, "ms": 0, "error": "65 No route to host"}
		}
		to.IP, pace = net.ParseIP(o.Group), 200*time.Microsecond
	}
	u, err := net.DialUDP("udp6", nil, to)
	if err != nil {
		return map[string]any{"sent": 0, "full": 0, "ms": 0, "error": err.Error()}
	}
	defer u.Close()
	start, data := time.Now(), make([]byte, o.Size)
	binary.BigEndian.PutUint16(data, uint16(o.ID))
	for i := 0; i < o.Count; i++ {
		binary.BigEndian.PutUint32(data[2:], uint32(i))
		for time.Since(start) < time.Duration(i)*pace {
			time.Sleep(50 * time.Microsecond)
		}
		if o.Group == "" || *lost == 0 || i%*lost != 1 {
			u.Write(data)
		}
	}
	return map[string]any{"sent": o.Count, "full": 3, "ms": time.Since(start).Milliseconds()}
}

// stay comes back whenever the connection ends, as the iPhone does while it sees the tablet's name.
func stay(tablet string, isGone func() bool) {
	for !isGone() {
		enter(tablet, 0, 4)
		time.Sleep(2 * time.Second)
	}
}

func enter(tablet string, tag, tries int) {
	var c net.Conn
	for i := 0; ; i++ { // A fresh interface has no usable address for a second or two.
		var err error
		if c, err = net.DialTimeout("tcp6", tablet, 5*time.Second); err == nil {
			break
		}
		fmt.Println("phone: entering the tablet:", err)
		if i == tries {
			return
		}
		time.Sleep(time.Second)
	}
	defer c.Close()
	fmt.Println("phone: entered the tablet, tag", tag)
	say(c, map[string]string{"tag": strconv.Itoa(tag), "app": "fake", "os": "0", "wifi": "이어지지 않음", "clock": time.Now().Format("15:04:05")})
	in := bufio.NewReaderSize(c, 65536)
	size := func() uint32 { var b [4]byte; io.ReadFull(in, b[:]); return binary.BigEndian.Uint32(b[:]) }
	packets := 0
	for {
		kind, err := in.ReadByte()
		if err != nil {
			fmt.Println("phone: tag", tag, "closed:", err)
			return
		}
		switch kind {
		case 'E':
			b, _ := in.ReadByte()
			c.Write([]byte{b})
		case 'D':
			n, out := size(), bufio.NewWriterSize(c, 1400)
			for start, i := time.Now(), uint32(0); i < n; i++ {
				if i%1400 == 0 {
					for time.Since(start) < time.Duration(i/1400)**slow {
						time.Sleep(100 * time.Microsecond)
					}
				}
				out.WriteByte(pattern(i))
			}
			out.Flush()
		case 'U':
			n, wrong := size(), uint32(0xffffffff)
			for i := uint32(0); i < n; i++ {
				if b, _ := in.ReadByte(); b != pattern(i) && wrong == 0xffffffff {
					wrong = i
				}
			}
			c.Write(binary.BigEndian.AppendUint32([]byte{'K'}, wrong))
		case 'J':
			text := make([]byte, size())
			io.ReadFull(in, text)
			var o order
			if err := json.Unmarshal(text, &o); err != nil {
				fmt.Println("phone: bad order", string(text), err)
				return
			}
			switch o.Do {
			case "burst":
				packets += o.Count
				say(c, burst(o, c.RemoteAddr().(*net.TCPAddr)))
			case "dial":
				if *drop && o.Count == 4 {
					*drop = false
					fmt.Println("phone: hangs up")
					return
				}
				for i := 0; i < o.Count; i++ {
					go enter(tablet, o.Tag, 0)
				}
				say(c, map[string]int{"dialing": o.Count})
			case "look":
				say(c, map[string]any{"sharing": sharing.Load(), "interfaces": []any{map[string]any{"name": "awdl0", "mtu": 1450, "보냄": packets, "보내기 실패": packets / 2}}})
			default:
				fmt.Println("phone: unknown order", string(text))
				return
			}
		default:
			fmt.Println("phone: unknown command", kind)
			return
		}
	}
}

func labels(name string) (b []byte) {
	for _, l := range strings.Split(name, ".") {
		b = append(append(b, byte(len(l))), l...)
	}
	return append(b, 0)
}

func answer(own net.IP) []byte {
	b := []byte{0, 0, 0x84, 0, 0, 0, 0, 1, 0, 0, 0, 2}
	record := func(name string, kind uint16, data []byte) {
		b = binary.BigEndian.AppendUint16(append(b, labels(name)...), kind)
		b = binary.BigEndian.AppendUint32(binary.BigEndian.AppendUint16(b, 1), 120)
		b = append(binary.BigEndian.AppendUint16(b, uint16(len(data))), data...)
	}
	record("_hiddenlink._tcp.local", 12, labels("HiddenLink._hiddenlink._tcp.local"))
	record("HiddenLink._hiddenlink._tcp.local", 33, append([]byte{0, 0, 0, 0, 0x1e, 0xda}, labels("phone.local")...))
	record("phone.local", 28, own.To16())
	return b
}

// file pours 24 Mbit/s for sixteen seconds into a port where nobody listens, as if AirDrop were sending something.
func file() {
	u, err := net.Dial("udp6", tablet.Load().(string)+"9")
	if err != nil {
		return
	}
	defer u.Close()
	fmt.Println("phone: sends a file")
	data := make([]byte, 1200)
	for start, sent := time.Now(), 0; time.Since(start) < 16*time.Second; time.Sleep(time.Millisecond) {
		for ; sent < int(time.Since(start).Seconds()*3e6); sent += len(data) {
			u.Write(data)
		}
	}
}

func main() {
	flag.Parse()
	name := flag.Arg(0)
	sharing.Store(true)
	person := make(chan os.Signal, 1)
	signal.Notify(person, syscall.SIGUSR1, syscall.SIGUSR2)
	go func() {
		for what := range person {
			if what == syscall.SIGUSR1 {
				go file()
			} else {
				sharing.Store(false)
			}
		}
	}()
	for {
		nif, err := net.InterfaceByName(name)
		if err != nil {
			time.Sleep(200 * time.Millisecond)
			continue
		}
		addrs, _ := nif.Addrs()
		var own net.IP
		for _, a := range addrs {
			if ip, _, _ := net.ParseCIDR(a.String()); ip.IsLinkLocalUnicast() {
				own = ip
			}
		}
		if own == nil {
			time.Sleep(200 * time.Millisecond)
			continue
		}
		fmt.Println("phone: link is up")
		group := &net.UDPAddr{IP: net.ParseIP("ff02::fb"), Port: 5353, Zone: name}
		c, err := net.ListenMulticastUDP("udp6", nif, group)
		if err != nil {
			fmt.Println("phone:", err)
			time.Sleep(time.Second)
			continue
		}
		entered := false
		buf := make([]byte, 9000)
		for {
			if _, err := net.InterfaceByIndex(nif.Index); err != nil {
				break
			}
			c.SetReadDeadline(time.Now().Add(time.Second))
			n, from, err := c.ReadFromUDP(buf)
			if err != nil {
				continue
			}
			text := string(buf[:n])
			if n > 12 && buf[2]&0x80 == 0 && strings.Contains(text, "\x0b_hiddenlink\x04_tcp") {
				if _, err := c.WriteToUDP(answer(own), group); err != nil {
					fmt.Println("phone:", err)
				}
			}
			if n > 12 && buf[2]&0x80 != 0 && strings.Contains(text, "\x0f_hiddenlink-tab\x04_tcp") && !entered {
				entered = true
				place := fmt.Sprintf("[%s%%%s]:", from.IP, name)
				tablet.Store(place)
				go stay(place+"7897", func() bool { _, err := net.InterfaceByIndex(nif.Index); return err != nil })
			}
		}
		c.Close()
		fmt.Println("phone: link is gone")
	}
}
