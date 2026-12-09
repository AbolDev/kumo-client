package mozilla

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// fake is a proxy of Mozilla on the framer: it answers every CONNECT with 200 (or with status), and gives back what it is sent.
type fake struct {
	connectProtocol bool
	status          int

	mu     sync.Mutex
	conns  int
	auths  []string
	hosts  []string
	paths  []string
	protos []string
}

func testCert(t *testing.T) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "127.0.0.1"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

func startFake(t *testing.T, f *fake) int {
	t.Helper()
	if f.status == 0 {
		f.status = 200
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{testCert(t)}, NextProtos: []string{"h2"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			nc, err := ln.Accept()
			if err != nil {
				return
			}
			f.mu.Lock()
			f.conns++
			f.mu.Unlock()
			go f.serve(nc)
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port
}

func (f *fake) serve(nc net.Conn) {
	defer nc.Close()
	_ = nc.SetDeadline(time.Now().Add(20 * time.Second))
	preface := make([]byte, len(http2.ClientPreface))
	if _, err := io.ReadFull(nc, preface); err != nil {
		return
	}
	fr := http2.NewFramer(nc, nc)
	fr.ReadMetaHeaders = hpack.NewDecoder(4096, nil)
	var settings []http2.Setting
	if f.connectProtocol {
		settings = append(settings, http2.Setting{ID: http2.SettingEnableConnectProtocol, Val: 1})
	}
	settings = append(settings, http2.Setting{ID: http2.SettingMaxConcurrentStreams, Val: 100})
	if err := fr.WriteSettings(settings...); err != nil {
		return
	}
	var encBuf = new(bytesBuffer)
	enc := hpack.NewEncoder(encBuf)
	type state struct {
		udp     bool
		pending []byte
	}
	streams := map[uint32]*state{}
	for {
		frame, err := fr.ReadFrame()
		if err != nil {
			return
		}
		switch f2 := frame.(type) {
		case *http2.SettingsFrame:
			if !f2.IsAck() {
				_ = fr.WriteSettingsAck()
			}
		case *http2.PingFrame:
			if !f2.IsAck() {
				_ = fr.WritePing(true, f2.Data)
			}
		case *http2.MetaHeadersFrame:
			st := &state{udp: false}
			f.mu.Lock()
			f.auths = append(f.auths, headerOf(f2, "proxy-authorization"))
			f.hosts = append(f.hosts, f2.PseudoValue("authority"))
			f.paths = append(f.paths, f2.PseudoValue("path"))
			f.protos = append(f.protos, f2.PseudoValue("protocol"))
			f.mu.Unlock()
			st.udp = f2.PseudoValue("protocol") == "connect-udp"
			streams[f2.StreamID] = st
			encBuf.Reset()
			_ = enc.WriteField(hpack.HeaderField{Name: ":status", Value: itoa(f.status)})
			_ = fr.WriteHeaders(http2.HeadersFrameParam{StreamID: f2.StreamID, BlockFragment: encBuf.Bytes(), EndHeaders: true})
		case *http2.DataFrame:
			st := streams[f2.StreamID]
			if st == nil {
				continue
			}
			data := append([]byte(nil), f2.Data()...)
			if n := len(data); n > 0 {
				_ = fr.WriteWindowUpdate(0, uint32(n))
				_ = fr.WriteWindowUpdate(f2.StreamID, uint32(n))
			}
			if st.udp {
				// Every capsule comes back as it came.
				st.pending = append(st.pending, data...)
				for {
					kind, n1 := parseVarint(st.pending)
					size, n2 := parseVarint(st.pending[min(n1, len(st.pending)):])
					if n1 == 0 || n2 == 0 || len(st.pending) < n1+n2+int(size) {
						break
					}
					end := n1 + n2 + int(size)
					if kind == 0 {
						_ = fr.WriteData(f2.StreamID, false, st.pending[:end])
					}
					st.pending = st.pending[end:]
				}
			} else if len(data) > 0 {
				_ = fr.WriteData(f2.StreamID, false, data)
			}
			if f2.StreamEnded() {
				_ = fr.WriteData(f2.StreamID, true, nil)
			}
		}
	}
}

func headerOf(f *http2.MetaHeadersFrame, name string) string {
	for _, h := range f.RegularFields() {
		if h.Name == name {
			return h.Value
		}
	}
	return ""
}

type bytesBuffer struct{ b []byte }

func (b *bytesBuffer) Write(p []byte) (int, error) { b.b = append(b.b, p...); return len(p), nil }
func (b *bytesBuffer) Reset()                      { b.b = b.b[:0] }
func (b *bytesBuffer) Bytes() []byte               { return b.b }

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var d []byte
	for ; n > 0; n /= 10 {
		d = append([]byte{byte('0' + n%10)}, d...)
	}
	return string(d)
}

func newClient(t *testing.T, port int, cfg Config) *Client {
	t.Helper()
	cfg.Host, cfg.Port, cfg.Insecure = "127.0.0.1", port, true
	cl, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(cl.Close)
	return cl
}

func ctx5(t *testing.T) context.Context {
	t.Helper()
	c, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	return c
}

func TestTCPThroughOneConnection(t *testing.T) {
	f := &fake{}
	cl := newClient(t, startFake(t, f), Config{Pass: "pass-one"})
	for i := 0; i < 3; i++ {
		c, err := cl.DialTCP(ctx5(t), "example.com:443")
		if err != nil {
			t.Fatal(err)
		}
		if _, err := c.Write([]byte("hello")); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, 5)
		if _, err := io.ReadFull(c, got); err != nil || string(got) != "hello" {
			t.Fatalf("got %q, %v", got, err)
		}
		_ = c.Close()
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.conns != 1 {
		t.Fatalf("%d connections to the proxy, want 1 for streams that do not overlap", f.conns)
	}
	if len(f.hosts) != 3 || f.hosts[0] != "example.com:443" || f.auths[0] != "Bearer pass-one" {
		t.Fatalf("what the proxy saw: %v %v", f.hosts, f.auths)
	}
}

func TestBigTransferKeepsItsOrder(t *testing.T) {
	f := &fake{}
	cl := newClient(t, startFake(t, f), Config{Pass: "p"})
	c, err := cl.DialTCP(ctx5(t), "example.com:443")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	data := make([]byte, 3<<20)
	for i := range data {
		data[i] = byte(i * 7)
	}
	go func() { _, _ = c.Write(data) }()
	got := make([]byte, len(data))
	if _, err := io.ReadFull(c, got); err != nil {
		t.Fatal(err)
	}
	for i := range data {
		if got[i] != data[i] {
			t.Fatalf("byte %d differs", i)
		}
	}
}

func TestRenewedPassIsUsedByTheNextStream(t *testing.T) {
	f := &fake{}
	file := filepath.Join(t.TempDir(), "pass")
	if err := os.WriteFile(file, []byte("first\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cl := newClient(t, startFake(t, f), Config{Pass: "initial", PassFile: file})
	open := func() {
		c, err := cl.DialTCP(ctx5(t), "example.com:443")
		if err != nil {
			t.Fatal(err)
		}
		_ = c.Close()
	}
	open()
	if err := os.WriteFile(file, []byte("second"), 0o600); err != nil {
		t.Fatal(err)
	}
	later := time.Now().Add(3 * time.Second)
	if err := os.Chtimes(file, later, later); err != nil {
		t.Fatal(err)
	}
	open()
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.auths[0] != "Bearer first" || f.auths[1] != "Bearer second" || f.conns != 1 {
		t.Fatalf("auths %v, connections %d", f.auths, f.conns)
	}
}

func TestRefusedPassIsAnError(t *testing.T) {
	cl := newClient(t, startFake(t, &fake{status: 407}), Config{Pass: "bad"})
	_, err := cl.DialTCP(ctx5(t), "example.com:443")
	var se *StatusError
	if !errors.As(err, &se) || se.Code != 407 {
		t.Fatalf("error %v", err)
	}
}

func TestPortsTheProxyDoesNotCarryAreRefusedHere(t *testing.T) {
	f := &fake{}
	cl := newClient(t, startFake(t, f), Config{Pass: "p"})
	if _, err := cl.DialTCP(ctx5(t), "example.com:25"); err == nil {
		t.Fatal("port 25 was dialled")
	}
	if _, err := cl.DialUDP(ctx5(t), "198.51.100.7", 53); err == nil {
		t.Fatal("UDP port 53 was dialled")
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.conns != 0 {
		t.Fatalf("%d connections were made for ports that are refused", f.conns)
	}
}

func TestUDPThroughConnectUDP(t *testing.T) {
	f := &fake{connectProtocol: true}
	cl := newClient(t, startFake(t, f), Config{Pass: "pass-udp"})
	u, err := cl.DialUDP(ctx5(t), "198.51.100.7", 443)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	for _, msg := range []string{"ping", "a second packet"} {
		if err := u.WritePacket([]byte(msg)); err != nil {
			t.Fatal(err)
		}
		got, err := u.ReadPacket()
		if err != nil || string(got) != msg {
			t.Fatalf("got %q, %v", got, err)
		}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.protos[0] != "connect-udp" || f.paths[0] != "/.well-known/masque/udp/198.51.100.7/443/" || f.auths[0] != "Bearer pass-udp" {
		t.Fatalf("what the proxy saw: %v %v %v", f.protos, f.paths, f.auths)
	}
}

func TestUDPNeedsTheExtendedConnect(t *testing.T) {
	cl := newClient(t, startFake(t, &fake{connectProtocol: false}), Config{Pass: "p"})
	if _, err := cl.DialUDP(ctx5(t), "198.51.100.7", 443); !errors.Is(err, ErrNoConnectProtocol) {
		t.Fatalf("error %v", err)
	}
}

// A proxy that speaks HTTP/1.1 only (what the first Kumo used): the client finds HTTP/2 does not work and goes on with CONNECT.
func TestProxyWithoutHTTP2FallsBackToHTTP1(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{testCert(t)}, NextProtos: []string{"http/1.1"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	var mu sync.Mutex
	var seen []string
	go func() {
		for {
			nc, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer nc.Close()
				_ = nc.SetDeadline(time.Now().Add(10 * time.Second))
				br := bufio.NewReader(nc)
				req, err := http.ReadRequest(br)
				if err != nil || req.Method != "CONNECT" {
					return
				}
				mu.Lock()
				seen = append(seen, req.Host+" "+req.Header.Get("Proxy-Authorization"))
				mu.Unlock()
				_, _ = io.WriteString(nc, "HTTP/1.1 200 Connection established\r\n\r\n")
				_, _ = io.Copy(nc, br)
			}()
		}
	}()
	cl := newClient(t, ln.Addr().(*net.TCPAddr).Port, Config{Pass: "pass-h1"})
	for i := 0; i < 2; i++ {
		c, err := cl.DialTCP(ctx5(t), "example.com:443")
		if err != nil {
			t.Fatal(err)
		}
		if _, err := c.Write([]byte("hello")); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, 5)
		if _, err := io.ReadFull(c, got); err != nil || string(got) != "hello" {
			t.Fatalf("got %q, %v", got, err)
		}
		_ = c.Close()
	}
	if cl.h2Down.Load() == 0 {
		t.Fatal("HTTP/2 was not marked as not working")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(seen) != 2 || seen[0] != "example.com:443 Bearer pass-h1" {
		t.Fatalf("what the proxy saw: %v", seen)
	}
}

func TestHTTP1OnlyNeverTriesHTTP2(t *testing.T) {
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{testCert(t)}, NextProtos: []string{"h2", "http/1.1"}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	var mu sync.Mutex
	var protos []string
	go func() {
		for {
			nc, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer nc.Close()
				_ = nc.SetDeadline(time.Now().Add(10 * time.Second))
				if tc, ok := nc.(*tls.Conn); ok && tc.Handshake() == nil {
					mu.Lock()
					protos = append(protos, tc.ConnectionState().NegotiatedProtocol)
					mu.Unlock()
				}
				br := bufio.NewReader(nc)
				req, err := http.ReadRequest(br)
				if err != nil || req.Method != "CONNECT" {
					return
				}
				_, _ = io.WriteString(nc, "HTTP/1.1 200 Connection established\r\n\r\n")
				_, _ = io.Copy(nc, br)
			}()
		}
	}()
	cl := newClient(t, ln.Addr().(*net.TCPAddr).Port, Config{Pass: "pass-h1", HTTP1Only: true})
	c, err := cl.DialTCP(ctx5(t), "example.com:443")
	if err != nil {
		t.Fatal(err)
	}
	_ = c.Close()
	if cl.h2Fails.Load() != 0 || cl.h2OK.Load() {
		t.Fatal("HTTP/2 was tried")
	}
	mu.Lock()
	defer mu.Unlock()
	// (More than one: connections are also made ready beforehand.)
	if len(protos) == 0 {
		t.Fatal("no connection was made")
	}
	for _, p := range protos {
		if p == "h2" {
			t.Fatalf("protocols negotiated: %v", protos)
		}
	}
}

// Many tunnels at once share the one HTTP/2 connection, and every one of them is answered (not only the first).
func TestManyTunnelsAtOnceShareOneConnection(t *testing.T) {
	f := &fake{}
	cl := newClient(t, startFake(t, f), Config{Pass: "p"})
	ctx := ctx5(t)
	const n = 24
	var wg sync.WaitGroup
	errs := make(chan error, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			c, err := cl.DialTCP(ctx, "example.com:443")
			if err != nil {
				errs <- err
				return
			}
			defer c.Close()
			msg := []byte(fmt.Sprintf("tunnel number %02d", i))
			if _, err := c.Write(msg); err != nil {
				errs <- err
				return
			}
			got := make([]byte, len(msg))
			if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, msg) {
				errs <- fmt.Errorf("got %q, %v", got, err)
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.conns != 1 || len(f.hosts) != n {
		t.Fatalf("%d connections and %d CONNECTs, want 1 and %d", f.conns, len(f.hosts), n)
	}
}

// The hello cut at the name still makes a TLS connection (the server gets the same bytes).
func TestCutHelloStillConnects(t *testing.T) {
	f := &fake{}
	cl := newClient(t, startFake(t, f), Config{Pass: "p", Frag: true})
	c, err := cl.DialTCP(ctx5(t), "example.com:443")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Write([]byte("hi")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, 2)
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "hi" {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestTheProxyIsReachedThroughTheDialOfTheChain(t *testing.T) {
	f := &fake{}
	var mu sync.Mutex
	var dialled []string
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		mu.Lock()
		dialled = append(dialled, addr)
		mu.Unlock()
		return (&net.Dialer{}).DialContext(ctx, network, addr)
	}
	cl := newClient(t, startFake(t, f), Config{Pass: "p", Dial: dial})
	c, err := cl.DialTCP(ctx5(t), "example.com:443")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Write([]byte("hi")); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, 2)
	if _, err := io.ReadFull(c, got); err != nil || string(got) != "hi" {
		t.Fatalf("got %q, %v", got, err)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(dialled) == 0 || dialled[0] != cl.authority() {
		t.Fatalf("the proxy was not dialled through the chain: %v", dialled)
	}
}

func TestNameOffsetFindsTheServerName(t *testing.T) {
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	go func() {
		_ = tls.Client(a, &tls.Config{ServerName: "proxy.example.net"}).Handshake()
	}()
	head := make([]byte, 5)
	if _, err := io.ReadFull(b, head); err != nil {
		t.Fatal(err)
	}
	rec := make([]byte, int(head[3])<<8|int(head[4]))
	if _, err := io.ReadFull(b, rec); err != nil {
		t.Fatal(err)
	}
	p := append(head, rec...)
	at := nameOffset(p)
	if at == 0 || string(p[at:at+len("proxy.example.net")]) != "proxy.example.net" {
		t.Fatalf("offset %d", at)
	}
}

func TestPipeKeepsTheOrderAndEnds(t *testing.T) {
	p := newPipe(7)
	data := []byte("the quick brown fox jumps over the lazy dog")
	go func() {
		for i := 0; i < len(data); i += 5 {
			_, _ = p.Write(data[i:min(i+5, len(data))])
		}
		p.closeWrite()
	}()
	got, err := io.ReadAll(p)
	if err != nil || !bytes.Equal(got, data) {
		t.Fatalf("got %q, %v", got, err)
	}
	if _, err := p.Write([]byte("x")); err == nil {
		t.Fatal("a write after the end was taken")
	}
}

func TestVarints(t *testing.T) {
	for _, v := range []uint64{0, 1, 63, 64, 16383, 16384, 1<<30 - 1, 1 << 30, 1<<62 - 1} {
		b := appendVarint(nil, v)
		got, n := parseVarint(b)
		if got != v || n != len(b) {
			t.Fatalf("%d: got %d (%d bytes of %d)", v, got, n, len(b))
		}
	}
}

func TestPathSegment(t *testing.T) {
	if got := pathSegment("2001:db8::1"); got != "2001%3Adb8%3A%3A1" {
		t.Fatal(got)
	}
}
