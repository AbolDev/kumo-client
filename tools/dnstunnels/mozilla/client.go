// Package mozilla carries TCP and UDP through the proxy of Mozilla (the one the Firefox browser's VPN uses). TCP goes as CONNECT
// streams that share one HTTP/2 connection (tcp.go), UDP as CONNECT-UDP flows on a connection of their own (udp.go); a proxy (or a
// network) that does not take HTTP/2 gets HTTP/1.1 CONNECT, one TLS connection a tunnel. The proof of the account is a pass (a JWT)
// sent as a Bearer; it is read again from a file when the file changes, so a renewed pass is used by the next stream with no
// reconnection.
package mozilla

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Config says where the proxy is and how to prove the account to it.
type Config struct {
	Host string
	Port int // 443 when 0

	// Pass is the pass (a JWT) of the account. With PassFile, the file is read again whenever it changes (the app writes a
	// renewed pass there) and Pass is only what is used until it has something.
	Pass     string
	PassFile string

	// UserAgent is sent with each CONNECT (the one of Firefox).
	UserAgent string

	// Frag sends the hello of TLS cut first (see tls.go); the other way is still tried when it does not get through.
	Frag bool

	// HTTP1Only sends every TCP connection as an HTTP/1.1 CONNECT of its own, and carries no UDP (which needs HTTP/2).
	HTTP1Only bool

	// Insecure skips the check of the certificate. Only tests set it.
	Insecure bool

	// Dial opens the TCP connections to the proxy (through the servers before this one in a chain); nil dials directly.
	Dial func(ctx context.Context, network, addr string) (net.Conn, error)
}

// TCPPortAllowed and UDPPortAllowed are what the proxy carries; anything else is refused here, without asking it.
func TCPPortAllowed(port int) bool { return port == 80 || port == 443 || port == 8080 || port == 8443 }

// UDPPortAllowed: 80, 443, 3478, 8080, 8443 and 49152-65534 (measured through the proxy; the other ports answer 502).
func UDPPortAllowed(port int) bool {
	return port == 80 || port == 443 || port == 3478 || port == 8080 || port == 8443 || (port >= 49152 && port <= 65534)
}

// Logf, when set, gets the notes about the connections to the proxy (the stage that failed, a change of the way).
var Logf func(format string, a ...any)

func logf(format string, a ...any) {
	if Logf != nil {
		Logf(format, a...)
	}
}

// ErrNoAnswer is a CONNECT the proxy did not answer in time.
var ErrNoAnswer = errors.New("the proxy did not answer the CONNECT")

// StatusError is an answer other than 2xx to a CONNECT.
type StatusError struct{ Code int }

func (e *StatusError) Error() string { return fmt.Sprintf("the proxy answered %d", e.Code) }

func refusedPass(err error) bool {
	var se *StatusError
	return errors.As(err, &se) && (se.Code == 401 || se.Code == 403 || se.Code == 407)
}

// dialError is a failure of the connection to the proxy itself (as against an answer of the proxy to a request).
type dialError struct {
	stage string
	err   error
}

func (e *dialError) Error() string { return e.stage + ": " + e.err.Error() }
func (e *dialError) Unwrap() error { return e.err }

// Client is the connections to the proxy.
type Client struct {
	cfg  Config
	auth *auth

	// wayAt is the way of starting TLS that worked last (an index in ways()).
	wayAt atomic.Int32

	// The HTTP/2 connection of the TCP tunnels, and the one of the UDP flows.
	h2mu   sync.Mutex
	h2     *h2Session
	h2dial sync.Mutex
	udpMu  sync.Mutex
	udp    *udpConn
	udpDl  sync.Mutex
	closed bool

	// h2Down is when (unix nanoseconds) HTTP/2 to the proxy was found not to work; until h2Retry TCP goes as HTTP/1.1 CONNECT, and
	// then HTTP/2 is tried again.
	h2Down  atomic.Int64
	h2OK    atomic.Bool  // a CONNECT has been answered over HTTP/2 at least once
	h2Fails atomic.Int32 // the CONNECTs in a row that HTTP/2 did not carry

	// warm are HTTP/1.1 connections to the proxy whose TLS is up and that wait for their CONNECT: a tunnel then costs one round
	// trip instead of three.
	warmMu  sync.Mutex
	warm    []*h1conn
	warming int
}

const (
	h2Retry = 3 * time.Minute
	// h2GiveUp is how many CONNECTs in a row HTTP/2 may fail to carry (with none carried in between) before HTTP/1.1 is used for a
	// while.
	h2GiveUp = 6

	warmTarget = 2                // how many HTTP/1.1 connections are kept ready
	warmMaxAge = 15 * time.Second // older ones are given up (the proxy closes idle connections)
)

// New makes a client; nothing is connected until the first stream is asked for.
func New(cfg Config) (*Client, error) {
	if cfg.Host == "" {
		return nil, errors.New("no proxy address")
	}
	if cfg.Port == 0 {
		cfg.Port = 443
	}
	if cfg.UserAgent == "" {
		cfg.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:140.0) Gecko/20100101 Firefox/140.0"
	}
	return &Client{cfg: cfg, auth: &auth{pass: strings.TrimSpace(cfg.Pass), file: cfg.PassFile}}, nil
}

// HTTP1Only says whether the client carries no HTTP/2 (so no UDP either).
func (cl *Client) HTTP1Only() bool { return cl.cfg.HTTP1Only }

func (cl *Client) authority() string {
	return net.JoinHostPort(cl.cfg.Host, strconv.Itoa(cl.cfg.Port))
}

// Close ends every connection.
func (cl *Client) Close() {
	cl.h2mu.Lock()
	cl.closed = true
	s := cl.h2
	cl.h2 = nil
	cl.h2mu.Unlock()
	if s != nil {
		s.close("")
	}
	cl.udpMu.Lock()
	u := cl.udp
	cl.udp = nil
	cl.udpMu.Unlock()
	if u != nil {
		u.fail(errUDPClosed)
	}
	cl.warmMu.Lock()
	for _, hc := range cl.warm {
		_ = hc.raw.Close()
	}
	cl.warm = nil
	cl.warmMu.Unlock()
}

func (cl *Client) isClosed() bool {
	cl.h2mu.Lock()
	defer cl.h2mu.Unlock()
	return cl.closed
}

// DialTCP opens a connection to addr (host:port) through the proxy.
func (cl *Client) DialTCP(ctx context.Context, addr string) (net.Conn, error) {
	host, ps, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	port, _ := strconv.Atoi(ps)
	if !TCPPortAllowed(port) {
		return nil, fmt.Errorf("the proxy of Mozilla does not carry port %d", port)
	}
	target := net.JoinHostPort(host, ps)
	if cl.cfg.HTTP1Only {
		return cl.dialH1(ctx, target)
	}
	if t := cl.h2Down.Load(); t != 0 {
		if time.Since(time.Unix(0, t)) < h2Retry {
			return cl.dialH1(ctx, target)
		}
		cl.h2Down.Store(0)
		logf("trying HTTP/2 to the proxy again")
	}
	var last error
	for attempt := 0; attempt < 3; attempt++ {
		s, err := cl.session(ctx)
		if err != nil {
			if errors.Is(err, errNoH2) {
				// The proxy (or something on the way) does not take HTTP/2.
				logf("HTTP/2 to the proxy: %v; HTTP/1.1 for %v", err, h2Retry)
				cl.h2Down.Store(time.Now().UnixNano())
				return cl.dialH1(ctx, target)
			}
			// No TCP or no TLS: HTTP/1.1 would take the same way, and need it for every tunnel.
			return nil, err
		}
		token := cl.auth.token()
		c, err := s.open(ctx, target, token, cl.cfg.UserAgent)
		if err == nil {
			s.unanswer.Store(0)
			cl.h2OK.Store(true)
			cl.h2Fails.Store(0)
			return c, nil
		}
		last = err
		switch {
		case refusedPass(err):
			if cl.auth.token() != token {
				continue // a renewed pass came meanwhile
			}
			return nil, err
		case errors.As(err, new(*StatusError)):
			return nil, err // the proxy's answer about this destination
		case ctx.Err() != nil:
			return nil, ctx.Err()
		case errors.Is(err, ErrNoAnswer):
			logf("CONNECT %s over HTTP/2: no answer in %v", target, answerLimit)
			if s.unanswer.Add(1) >= stuckAfter {
				s.close(fmt.Sprintf("%d CONNECTs in a row were not answered", stuckAfter))
			}
			if !cl.h2OK.Load() && cl.h2Fails.Add(1) >= h2GiveUp {
				logf("HTTP/2 to the proxy carries nothing; HTTP/1.1 for %v", h2Retry)
				cl.h2Down.Store(time.Now().UnixNano())
			}
			// The time that is left goes to HTTP/1.1, which does not share a connection.
			return cl.dialH1(ctx, target)
		default:
			// The connection broke under the stream (closed, going away, reset): a new one.
			logf("CONNECT %s over HTTP/2: %v", target, err)
			if connFailure(err) || !s.usable() {
				s.close("")
			}
		}
	}
	return nil, last
}

// session is the HTTP/2 connection of the TCP tunnels: the one there is while it works, else a new one.
func (cl *Client) session(ctx context.Context) (*h2Session, error) {
	if s := cl.current(); s != nil {
		return s, nil
	}
	cl.h2dial.Lock()
	defer cl.h2dial.Unlock()
	if s := cl.current(); s != nil {
		return s, nil
	}
	s, err := cl.dialH2(ctx)
	if err != nil {
		return nil, err
	}
	cl.h2mu.Lock()
	if cl.closed {
		cl.h2mu.Unlock()
		s.close("")
		return nil, net.ErrClosed
	}
	cl.h2 = s
	cl.h2mu.Unlock()
	return s, nil
}

func (cl *Client) current() *h2Session {
	cl.h2mu.Lock()
	defer cl.h2mu.Unlock()
	if cl.h2 != nil && cl.h2.usable() {
		return cl.h2
	}
	return nil
}

// DialUDP opens a flow to host:port through the proxy.
func (cl *Client) DialUDP(ctx context.Context, host string, port int) (*UDPConn, error) {
	if !UDPPortAllowed(port) {
		return nil, errors.New("the proxy of Mozilla does not carry UDP to this port")
	}
	if cl.cfg.HTTP1Only {
		return nil, errors.New("UDP needs HTTP/2 to the proxy")
	}
	var last error
	for attempt := 0; attempt < 3; attempt++ {
		c, err := cl.udpConn(ctx)
		if err != nil {
			return nil, err
		}
		token := cl.auth.token()
		u, err := c.open(ctx, cl.authority(), host, port, token, cl.cfg.UserAgent)
		if err == nil {
			return u, nil
		}
		last = err
		switch {
		case refusedPass(err):
			if cl.auth.token() != token {
				continue
			}
			return nil, err
		case errors.As(err, new(*StatusError)), errors.Is(err, ErrNoAnswer):
			return nil, err
		case ctx.Err() != nil:
			return nil, ctx.Err()
		case errors.Is(err, ErrBusy):
			cl.udpMu.Lock()
			if cl.udp == c {
				cl.udp = nil // a new one for the next flows; this one ends with its own
			}
			cl.udpMu.Unlock()
		default:
			c.fail(err)
		}
	}
	return nil, last
}

// udpConn is the connection of the UDP flows: the one there is while it takes streams, else a new one.
func (cl *Client) udpConn(ctx context.Context) (*udpConn, error) {
	get := func() *udpConn {
		cl.udpMu.Lock()
		defer cl.udpMu.Unlock()
		if cl.udp != nil && cl.udp.usable() {
			return cl.udp
		}
		return nil
	}
	if c := get(); c != nil {
		return c, nil
	}
	cl.udpDl.Lock()
	defer cl.udpDl.Unlock()
	if c := get(); c != nil {
		return c, nil
	}
	c, err := cl.dialUDPConn(ctx)
	if err != nil {
		return nil, err
	}
	if cl.isClosed() {
		c.fail(errUDPClosed)
		return nil, net.ErrClosed
	}
	cl.udpMu.Lock()
	cl.udp = c
	cl.udpMu.Unlock()
	return c, nil
}

// ---------------------------------------------------------------- HTTP/1.1

// dialH1 opens a connection to target with an HTTP/1.1 CONNECT through the proxy, on a TLS connection of its own.
func (cl *Client) dialH1(ctx context.Context, target string) (net.Conn, error) {
	var last error
	for attempt := 0; attempt < 2; attempt++ {
		token := cl.auth.token()
		c, err := cl.connectH1(ctx, target, token)
		if err == nil {
			return c, nil
		}
		last = err
		if !refusedPass(err) || cl.auth.token() == token {
			break
		}
	}
	logf("HTTP/1.1 CONNECT %s: %v", target, last)
	return nil, last
}

// h1conn is a connection to the proxy with its TLS up, before any CONNECT.
type h1conn struct {
	raw net.Conn
	tc  net.Conn
	at  time.Time
}

// connectH1 makes a tunnel to target: on a connection that was made ready beforehand when there is one, else on a new one.
func (cl *Client) connectH1(ctx context.Context, target, token string) (net.Conn, error) {
	if hc := cl.takeWarm(); hc != nil {
		cl.warmUp()
		c, err := cl.connectOn(ctx, hc, target, token)
		if err == nil || errors.As(err, new(*StatusError)) {
			return c, err
		}
		// The proxy had closed it while it waited: a new one.
	}
	hc, err := cl.openH1(ctx)
	if err != nil {
		return nil, err
	}
	cl.warmUp()
	return cl.connectOn(ctx, hc, target, token)
}

// takeWarm gives the newest ready connection (and ends the ones that waited too long), or nil.
func (cl *Client) takeWarm() *h1conn {
	cl.warmMu.Lock()
	defer cl.warmMu.Unlock()
	var got *h1conn
	for len(cl.warm) > 0 {
		hc := cl.warm[len(cl.warm)-1]
		cl.warm = cl.warm[:len(cl.warm)-1]
		if time.Since(hc.at) > warmMaxAge {
			_ = hc.raw.Close()
			continue
		}
		got = hc
		break
	}
	keep := cl.warm[:0]
	for _, hc := range cl.warm {
		if time.Since(hc.at) > warmMaxAge {
			_ = hc.raw.Close()
		} else {
			keep = append(keep, hc)
		}
	}
	cl.warm = keep
	return got
}

// warmUp makes connections ready in the background, up to [warmTarget].
func (cl *Client) warmUp() {
	cl.warmMu.Lock()
	n := warmTarget - len(cl.warm) - cl.warming
	if n <= 0 || cl.isClosed() {
		cl.warmMu.Unlock()
		return
	}
	cl.warming += n
	cl.warmMu.Unlock()
	for i := 0; i < n; i++ {
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			hc, err := cl.openH1(ctx)
			cancel()
			cl.warmMu.Lock()
			cl.warming--
			if err != nil || cl.isClosed() {
				cl.warmMu.Unlock()
				if hc != nil {
					_ = hc.raw.Close()
				}
				return
			}
			cl.warm = append(cl.warm, hc)
			cl.warmMu.Unlock()
		}()
	}
}

// openH1 connects to the proxy and does the TLS (no CONNECT yet).
func (cl *Client) openH1(ctx context.Context) (*h1conn, error) {
	dctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	tc, wc, err := cl.dialTLS(dctx, alpnH1)
	if err != nil {
		return nil, err
	}
	return &h1conn{raw: wc, tc: tc, at: time.Now()}, nil
}

// connectOn sends the CONNECT for target on a connection that is ready and reads the answer.
func (cl *Client) connectOn(ctx context.Context, hc *h1conn, target, token string) (net.Conn, error) {
	raw, tc := hc.raw, hc.tc
	dl := time.Now().Add(answerLimit)
	if d, ok := ctx.Deadline(); ok && d.Before(dl) {
		dl = d
	}
	_ = raw.SetDeadline(dl)
	req := "CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\nProxy-Authorization: Bearer " + token +
		"\r\nUser-Agent: " + cl.cfg.UserAgent + "\r\n\r\n"
	if _, err := io.WriteString(tc, req); err != nil {
		_ = raw.Close()
		return nil, &dialError{"connect", err}
	}
	br := bufio.NewReader(tc)
	resp, err := http.ReadResponse(br, &http.Request{Method: "CONNECT"})
	if err != nil {
		_ = raw.Close()
		return nil, &dialError{"answer", err}
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		_ = raw.Close()
		return nil, &StatusError{Code: resp.StatusCode}
	}
	_ = raw.SetDeadline(time.Time{})
	if br.Buffered() > 0 {
		return &bufConn{Conn: tc, br: br}, nil
	}
	return tc, nil
}

// bufConn is a connection whose first bytes were already read into a buffer.
type bufConn struct {
	net.Conn
	br *bufio.Reader
}

func (b *bufConn) Read(p []byte) (int, error) { return b.br.Read(p) }

// ---------------------------------------------------------------- the pass

type auth struct {
	pass string
	file string

	mu  sync.Mutex
	mod time.Time
	cur string
}

func (a *auth) token() string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.file != "" {
		if st, err := os.Stat(a.file); err == nil && !st.ModTime().Equal(a.mod) {
			if b, err := os.ReadFile(a.file); err == nil {
				if t := strings.TrimSpace(string(b)); t != "" {
					a.cur, a.mod = t, st.ModTime()
				}
			}
		}
	}
	if a.cur != "" {
		return a.cur
	}
	return a.pass
}
