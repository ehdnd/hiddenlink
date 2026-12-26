package adb

import (
	"bytes"
	"context"
	"crypto/rsa"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestKeyIsReusedAndEncodedForAdbd(t *testing.T) {
	path := filepath.Join(t.TempDir(), "adbkey")
	first, err := LoadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	second, err := LoadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	if first.publicKey() != second.publicKey() {
		t.Fatal("reloaded key differs")
	}
	encoded, name, _ := strings.Cut(first.publicKey(), " ")
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(raw) != 524 || name != keyName {
		t.Fatalf("len=%d name=%q err=%v", len(raw), name, err)
	}
	n := bigFromLittle(raw[8:264])
	rr := bigFromLittle(raw[264:520])
	if words := binary.LittleEndian.Uint32(raw); words != 64 {
		t.Errorf("words = %d", words)
	}
	if n.Cmp(first.private.N) != 0 || binary.LittleEndian.Uint32(raw[520:]) != uint32(first.private.E) {
		t.Error("modulus or exponent differs")
	}
	// n * n0inv ≡ -1 (mod 2^32), rr = 2^4096 mod n
	if got := binary.LittleEndian.Uint32(raw[8:]) * binary.LittleEndian.Uint32(raw[4:]); got != 0xffffffff {
		t.Errorf("n0 * n0inv = %#x", got)
	}
	if want := new(big.Int).Exp(big.NewInt(2), big.NewInt(4096), n); rr.Cmp(want) != 0 {
		t.Error("rr differs")
	}
}

func bigFromLittle(b []byte) *big.Int {
	b = slices.Clone(b)
	slices.Reverse(b)
	return new(big.Int).SetBytes(b)
}

func TestSpake2AgreesOnlyWithSamePassword(t *testing.T) {
	exchange := func(a, b string) ([]byte, []byte) {
		client, err := newSpake2(true, []byte(a))
		if err != nil {
			t.Fatal(err)
		}
		server, err := newSpake2(false, []byte(b))
		if err != nil {
			t.Fatal(err)
		}
		k1, err1 := client.key(server.message)
		k2, err2 := server.key(client.message)
		if err1 != nil || err2 != nil {
			t.Fatal(err1, err2)
		}
		return k1, k2
	}
	for range 8 {
		if a, b := exchange("123456", "123456"); !bytes.Equal(a, b) || len(a) != 64 {
			t.Fatal("same password, different keys")
		}
		if a, b := exchange("123456", "123457"); bytes.Equal(a, b) {
			t.Fatal("different passwords, same key")
		}
	}
}

func TestPair(t *testing.T) {
	key := testKey(t)
	for _, c := range []struct {
		code string
		want error
	}{{"314159", nil}, {"271828", ErrWrongCode}} {
		stored := make(chan string, 1)
		addr := serve(t, key, func(conn *tls.Conn) { stored <- acceptPairing(conn, "314159") })
		if err := Pair(t.Context(), addr, c.code, key); !errors.Is(err, c.want) {
			t.Errorf("code %s: %v, want %v", c.code, err, c.want)
		}
		if got := <-stored; c.want == nil && got != key.publicKey() {
			t.Errorf("device stored %q", got)
		}
	}
}

func TestShell(t *testing.T) {
	key := testKey(t)
	known := &key.private.PublicKey
	addr := fakeDaemon(t, func(peer *rsa.PublicKey) bool { return peer.Equal(known) })
	if out, err := Shell(t.Context(), addr, "id", key); err != nil || out != "ran: id" {
		t.Errorf("out=%q err=%v", out, err)
	}
	if _, err := Shell(t.Context(), addr, "id", testKey(t)); !errors.Is(err, ErrNotPaired) {
		t.Errorf("unknown key: %v", err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer cancel()
	if _, err := Shell(ctx, addr, "hang", key); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("hang: %v", err)
	}
}

func TestDamagedKeyIsReplaced(t *testing.T) {
	path := filepath.Join(t.TempDir(), "adbkey")
	if err := os.WriteFile(path, []byte("half a key"), 0o600); err != nil {
		t.Fatal(err)
	}
	fresh, err := LoadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := LoadKey(path); err != nil || again.publicKey() != fresh.publicKey() {
		t.Errorf("replacement was not saved: %v", err)
	}
}

func TestCommandExitCodes(t *testing.T) {
	path := filepath.Join(t.TempDir(), "adbkey")
	key, err := LoadKey(path)
	if err != nil {
		t.Fatal(err)
	}
	port := func(addr string) string { _, p, _ := net.SplitHostPort(addr); return p }
	pairing := func() string {
		return port(serve(t, key, func(conn *tls.Conn) { acceptPairing(conn, "314159") }))
	}
	daemon := port(fakeDaemon(t, func(peer *rsa.PublicKey) bool { return peer.Equal(&key.private.PublicKey) }))
	closed := listen(t)
	closed.Close()
	stranger := filepath.Join(t.TempDir(), "other")
	for _, c := range []struct {
		args   []string
		code   int
		output string
	}{
		{[]string{"adb-pair", path, pairing(), "314159"}, exitOK, ""},
		{[]string{"adb-pair", path, pairing(), "000000"}, exitNotAccepted, "wrong pairing code\n"},
		{[]string{"adb-shell", path, daemon, "id"}, exitOK, "ran: id"},
		{[]string{"adb-shell", stranger, daemon, "id"}, exitNotAccepted, "adbd does not know this key\n"},
		{[]string{"adb-shell", path, port(closed.Addr().String()), "id"}, exitFailed, ""},
		{[]string{"adb-shell", path, daemon}, exitUsage, ""},
		{[]string{"adb-reboot", path, daemon, ""}, exitUsage, ""},
	} {
		var out strings.Builder
		if code := Command(t.Context(), c.args, &out); code != c.code {
			t.Errorf("%v: exit %d, want %d (%s)", c.args, code, c.code, out.String())
		}
		if c.output != "" && out.String() != c.output {
			t.Errorf("%v: output %q, want %q", c.args, out.String(), c.output)
		}
	}
}

func testKey(t *testing.T) *Key {
	t.Helper()
	key, err := LoadKey(filepath.Join(t.TempDir(), "adbkey"))
	if err != nil {
		t.Fatal(err)
	}
	return key
}

// serve는 기기 쪽 페어링 서버처럼 처음부터 TLS로 한 번 받는다.
func serve(t *testing.T, device *Key, handle func(*tls.Conn)) string {
	listener := listen(t)
	go func() {
		raw, err := listener.Accept()
		if err != nil {
			return
		}
		defer raw.Close()
		conn := tls.Server(raw, serverConfig(device, nil))
		if conn.Handshake() == nil {
			handle(conn)
		}
	}()
	return listener.Addr().String()
}

func acceptPairing(conn *tls.Conn, code string) string {
	channel, err := agreeOnKey(conn, code, false)
	if err != nil {
		return err.Error()
	}
	sealed, err := readPairing(conn, typePeerInfo)
	if err != nil {
		return err.Error()
	}
	info, err := channel.open(sealed)
	if err != nil {
		return "" // 실제 adbd처럼 그냥 끊는다.
	}
	writePairing(conn, typePeerInfo, channel.seal(make([]byte, peerInfoSize)))
	return string(bytes.TrimRight(info[1:], "\x00"))
}

func fakeDaemon(t *testing.T, allowed func(*rsa.PublicKey) bool) string {
	listener := listen(t)
	device := testKey(t)
	go func() {
		for {
			raw, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer raw.Close()
				serveDaemon(raw, serverConfig(device, allowed))
			}()
		}
	}()
	return listener.Addr().String()
}

func serveDaemon(raw net.Conn, config *tls.Config) {
	if p, err := readPacket(raw); err != nil || p.command != cmdConnect {
		return
	}
	writePacket(raw, packet{command: cmdStartTLS, arg0: tlsVersion})
	if p, err := readPacket(raw); err != nil || p.command != cmdStartTLS {
		return
	}
	conn := tls.Server(raw, config)
	if conn.Handshake() != nil {
		return
	}
	writePacket(conn, packet{cmdConnect, protocolVersion, maxPayload, []byte("device::features=shell_v2")})
	p, err := readPacket(conn)
	if err != nil {
		return
	}
	command := strings.TrimSuffix(strings.TrimPrefix(string(p.data), "shell:"), "\x00")
	writePacket(conn, packet{command: cmdOkay, arg0: 7, arg1: p.arg0})
	if command == "hang" {
		io.Copy(io.Discard, conn)
		return
	}
	for _, part := range []string{"ran: ", command} {
		writePacket(conn, packet{cmdWrite, 7, p.arg0, []byte(part)})
		if ack, err := readPacket(conn); err != nil || ack.command != cmdOkay || ack.arg1 != 7 {
			return
		}
	}
	writePacket(conn, packet{command: cmdClose, arg0: 7, arg1: p.arg0})
	io.Copy(io.Discard, conn)
}

func serverConfig(device *Key, allowed func(*rsa.PublicKey) bool) *tls.Config {
	return &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{device.cert},
		ClientAuth:   tls.RequireAnyClientCert,
		VerifyConnection: func(state tls.ConnectionState) error {
			if allowed != nil && !allowed(state.PeerCertificates[0].PublicKey.(*rsa.PublicKey)) {
				return errors.New("unknown key")
			}
			return nil
		},
	}
}

func listen(t *testing.T) net.Listener {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	return listener
}
