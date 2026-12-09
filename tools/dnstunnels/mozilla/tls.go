package mozilla

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"sync/atomic"
	"time"

	utls "github.com/refraction-networking/utls"
)

// The TLS of a connection to the proxy. It starts with the hello of Firefox: the proxy sits behind Fastly, which tells clients
// apart by their hello. A network (or a server) that does not finish that handshake is tried with Go's own hello. The hello goes
// out whole, or cut into TCP segments in the middle of the server's name, for a network that filters by the name and does not put
// segments back together (the server gets the very same bytes). The way that worked last is the first one tried next time.

const (
	alpnH2 = "h2"
	alpnH1 = "http/1.1"
)

var (
	errNoH2 = errors.New("the proxy did not take HTTP/2")
	errNoH1 = errors.New("the proxy did not take HTTP/1.1")

	// goSessions lets a new connection with Go's hello resume TLS, which saves the time of a full handshake when the network cuts
	// connections and they are made again.
	goSessions = tls.NewLRUClientSessionCache(32)
)

// handshakeError is a failure of TLS itself, which another hello or another way of sending it may get past (as against a failure
// to connect at all).
type handshakeError struct{ err error }

func (e *handshakeError) Error() string { return e.err.Error() }
func (e *handshakeError) Unwrap() error { return e.err }

// tlsWay is one way of starting TLS: the hello of Firefox or of Go, sent whole or cut.
type tlsWay struct {
	goHello bool
	split   bool
}

func (w tlsWay) String() string {
	s := "the hello of Firefox"
	if w.goHello {
		s = "the hello of Go"
	}
	if w.split {
		return s + ", cut"
	}
	return s + ", whole"
}

// ways is the order the ways are tried in: the one the configuration prefers (cut or whole) first, then the other, then Go's hello.
func (cl *Client) ways() []tlsWay {
	split := cl.cfg.Frag
	return []tlsWay{{split: split}, {split: !split}, {goHello: true, split: split}}
}

// dialTLS connects to the proxy and does TLS for proto (alpnH2 or alpnH1). It returns the TLS connection and the TCP one under it,
// which says when bytes last came.
func (cl *Client) dialTLS(ctx context.Context, proto string) (net.Conn, *watchConn, error) {
	ways := cl.ways()
	start := int(cl.wayAt.Load()) % len(ways)
	var last error
	for i := 0; i < len(ways); i++ {
		at := (start + i) % len(ways)
		actx, cancel := ctx, context.CancelFunc(func() {})
		if dl, ok := ctx.Deadline(); ok && i < len(ways)-1 {
			// A network that drops a hello says nothing: the time is shared, so that the next way still has some.
			actx, cancel = context.WithTimeout(ctx, time.Until(dl)/2)
		}
		tc, wc, err := cl.dialWay(actx, ways[at], proto)
		cancel()
		if err == nil {
			if at != start {
				cl.wayAt.Store(int32(at))
				logf("TLS to the proxy: %s from now on", ways[at])
			}
			return tc, wc, nil
		}
		last = err
		var he *handshakeError
		if !errors.As(err, &he) || ctx.Err() != nil {
			return nil, nil, err
		}
		logf("TLS to the proxy with %s: %v", ways[at], err)
	}
	return nil, nil, last
}

func (cl *Client) dialWay(ctx context.Context, w tlsWay, proto string) (net.Conn, *watchConn, error) {
	dial := cl.cfg.Dial
	if dial == nil {
		dial = (&net.Dialer{}).DialContext
	}
	raw, err := dial(ctx, "tcp", cl.authority())
	if err != nil {
		return nil, nil, &dialError{"tcp", err}
	}
	if t, ok := raw.(*net.TCPConn); ok {
		_ = t.SetNoDelay(true)
		_ = t.SetKeepAlive(true)
		_ = t.SetKeepAlivePeriod(20 * time.Second)
	}
	wc := &watchConn{Conn: raw}
	wc.lastRead.Store(time.Now().UnixNano())
	var nc net.Conn = wc
	if w.split {
		nc = &splitConn{Conn: wc}
	}
	// (A handshake that is not finished in time is cut by the deadline: the context alone does not stop a read.)
	if dl, ok := ctx.Deadline(); ok {
		_ = raw.SetDeadline(dl)
	}
	tc, err := cl.handshake(ctx, nc, w.goHello, proto)
	if err != nil {
		_ = raw.Close()
		if errors.Is(err, errNoH2) || errors.Is(err, errNoH1) {
			return nil, nil, err
		}
		return nil, nil, &handshakeError{&dialError{"tls", err}}
	}
	_ = raw.SetDeadline(time.Time{})
	return tc, wc, nil
}

// handshake does TLS on nc, offering what Firefox offers for proto, and checks that the server took proto.
func (cl *Client) handshake(ctx context.Context, nc net.Conn, goHello bool, proto string) (net.Conn, error) {
	offer := []string{alpnH2, alpnH1}
	if proto == alpnH1 {
		// Offered alone, so that a server that prefers HTTP/2 takes HTTP/1.1.
		offer = []string{alpnH1}
	}
	var conn net.Conn
	var got string
	if goHello {
		c := tls.Client(nc, &tls.Config{
			ServerName:         cl.cfg.Host,
			NextProtos:         offer,
			MinVersion:         tls.VersionTLS12,
			ClientSessionCache: goSessions,
			InsecureSkipVerify: cl.cfg.Insecure,
		})
		if err := c.HandshakeContext(ctx); err != nil {
			return nil, err
		}
		conn, got = c, c.ConnectionState().NegotiatedProtocol
	} else {
		uc := utls.UClient(nc, &utls.Config{ServerName: cl.cfg.Host, InsecureSkipVerify: cl.cfg.Insecure}, utls.HelloCustom)
		spec, err := utls.UTLSIdToSpec(utls.HelloFirefox_Auto)
		if err != nil {
			return nil, err
		}
		for _, e := range spec.Extensions {
			if a, ok := e.(*utls.ALPNExtension); ok {
				a.AlpnProtocols = offer
			}
		}
		if err := uc.ApplyPreset(&spec); err != nil {
			return nil, err
		}
		if err := uc.HandshakeContext(ctx); err != nil {
			return nil, err
		}
		conn, got = uc, uc.ConnectionState().NegotiatedProtocol
	}
	if got == proto || (proto == alpnH1 && got == "") {
		return conn, nil
	}
	_ = conn.Close()
	if proto == alpnH2 {
		return nil, fmt.Errorf("%w (it chose %q)", errNoH2, got)
	}
	return nil, fmt.Errorf("%w (it chose %q)", errNoH1, got)
}

// watchConn is the TCP connection under the TLS of a connection to the proxy: it says when bytes last came, and how much was sent
// since then (an upload that fills the link delays the answers, which is not a dead connection).
type watchConn struct {
	net.Conn
	lastRead      atomic.Int64 // unix nanoseconds
	sentSinceRead atomic.Int64
}

func (w *watchConn) Read(p []byte) (int, error) {
	n, err := w.Conn.Read(p)
	if n > 0 {
		w.lastRead.Store(time.Now().UnixNano())
		w.sentSinceRead.Store(0)
	}
	return n, err
}

func (w *watchConn) Write(p []byte) (int, error) {
	n, err := w.Conn.Write(p)
	w.sentSinceRead.Add(int64(n))
	return n, err
}

// readSince says whether bytes came at t or later.
func (w *watchConn) readSince(t time.Time) bool { return w.lastRead.Load() >= t.UnixNano() }

// uploading says whether much was sent since bytes last came.
func (w *watchConn) uploading() bool { return w.sentSinceRead.Load() >= 256<<10 }

// silentFor is how long no bytes came.
func (w *watchConn) silentFor() time.Duration { return time.Since(time.Unix(0, w.lastRead.Load())) }

// splitConn sends the hello of TLS (the first thing written to it) as three TCP segments, cut around the first letter of the
// server's name, or after the first byte when the hello has no name. Everything else goes as it is.
type splitConn struct {
	net.Conn
	done bool
}

func (c *splitConn) Write(p []byte) (int, error) {
	if c.done || len(p) < 6 || p[0] != 0x16 || p[5] != 0x01 {
		return c.Conn.Write(p)
	}
	c.done = true
	var parts [][]byte
	if at := nameOffset(p); at > 0 && at+1 < len(p) {
		parts = [][]byte{p[:at], p[at : at+1], p[at+1:]}
	} else {
		parts = [][]byte{p[:1], p[1:]}
	}
	total := 0
	for i, part := range parts {
		n, err := c.Conn.Write(part)
		total += n
		if err != nil {
			return total, err
		}
		if i < len(parts)-1 {
			// (Without a pause the system may still join the segments.)
			time.Sleep(2 * time.Millisecond)
		}
	}
	return total, nil
}

// nameOffset is where the server's name starts in p, a record that holds a ClientHello (0 when it has none or does not read).
func nameOffset(p []byte) int {
	at := 5 + 4 + 2 + 32 // the record header, the handshake header, the version, the random
	skip := func(lengthBytes int) bool {
		if at+lengthBytes > len(p) {
			return false
		}
		n := 0
		for _, b := range p[at : at+lengthBytes] {
			n = n<<8 | int(b)
		}
		at += lengthBytes + n
		return at <= len(p)
	}
	// The session ID, the cipher suites, the compression methods.
	if !skip(1) || !skip(2) || !skip(1) || at+2 > len(p) {
		return 0
	}
	end := min(at+2+int(binary.BigEndian.Uint16(p[at:])), len(p))
	at += 2
	for at+4 <= end {
		kind := binary.BigEndian.Uint16(p[at:])
		size := int(binary.BigEndian.Uint16(p[at+2:]))
		body := at + 4
		if body+size > end {
			return 0
		}
		if kind == 0 { // server_name: the list's length (2), the name's type (1), its length (2)
			if size < 6 || p[body+2] != 0 {
				return 0
			}
			if n := int(binary.BigEndian.Uint16(p[body+3:])); n == 0 || body+5+n > end {
				return 0
			}
			return body + 5
		}
		at = body + size
	}
	return 0
}
