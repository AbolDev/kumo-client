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

	utls "github.com/refraction-networking/utls"
	"golang.org/x/net/http2/hpack"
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

	// Frag cuts the hello of the TLS connection into two records, sent apart, for a network that filters by the name in it.
	Frag bool

	// HTTP1Only sends every TCP connection as an HTTP/1.1 CONNECT of its own, and carries no UDP (which needs HTTP/2).
	HTTP1Only bool

	// MaxConns is the most connections to the proxy that carry TCP (4 when 0).
	MaxConns int

	// Insecure skips the check of the certificate. Only tests set it.
	Insecure bool
}

// TCPPorts and UDPPorts are what the proxy carries; anything else is refused here, without asking it.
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

// Client is the pools of connections to the proxy.
type Client struct {
	cfg  Config
	auth *auth
	tcp  *pool
	udp  *pool

	// h2Down is when (unix nanoseconds) HTTP/2 to the proxy was found not to work; until h2Retry TCP goes as HTTP/1.1 CONNECT, one
	// connection each, the way an HTTP proxy is used, and a probe in the background looks again after that.
	h2Down  atomic.Int64
	h2OK    atomic.Bool // a CONNECT has been answered over HTTP/2 at least once
	h2Fails atomic.Int32 // the CONNECTs in a row that HTTP/2 did not carry
	probing atomic.Bool

	// warm are connections to the proxy whose TLS is up and that wait for their CONNECT (HTTP/1.1 only): a tunnel then costs one
	// round trip instead of three, which is what a page that opens a dozen of them needs.
	warmMu  sync.Mutex
	warm    []*h1conn
	warming int
	closed  bool
}

const h2Retry = 3 * time.Minute

const (
	warmTarget = 3                // how many are kept ready
	warmMaxAge = 15 * time.Second // older ones are given up (the proxy closes idle connections)
)

// dialError is a failure of the connection to the proxy itself (as against an answer of the proxy to a request).
type dialError struct {
	stage string
	err   error
}

func (e *dialError) Error() string { return e.stage + ": " + e.err.Error() }
func (e *dialError) Unwrap() error { return e.err }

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
	if cfg.MaxConns <= 0 {
		cfg.MaxConns = 4
	}
	cl := &Client{cfg: cfg, auth: &auth{pass: strings.TrimSpace(cfg.Pass), file: cfg.PassFile}}
	cl.tcp = &pool{cl: cl, max: cfg.MaxConns, spread: 12}
	cl.udp = &pool{cl: cl, max: 2, spread: 64, needConnect: true}
	return cl, nil
}

// HTTP1Only says whether the client carries no HTTP/2 (so no UDP either).
func (cl *Client) HTTP1Only() bool { return cl.cfg.HTTP1Only }

// Close ends every connection.
func (cl *Client) Close() {
	cl.tcp.close()
	cl.udp.close()
	cl.warmMu.Lock()
	cl.closed = true
	for _, hc := range cl.warm {
		_ = hc.raw.Close()
	}
	cl.warm = nil
	cl.warmMu.Unlock()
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
		if time.Since(time.Unix(0, t)) > h2Retry {
			cl.probeH2()
		}
		return cl.dialH1(ctx, target)
	}
	t0 := time.Now()
	s, err := cl.open(ctx, cl.tcp, func(token string) []hpack.HeaderField {
		return []hpack.HeaderField{
			{Name: ":method", Value: "CONNECT"},
			{Name: ":authority", Value: target},
			{Name: "proxy-authorization", Value: "Bearer " + token, Sensitive: true},
			{Name: "user-agent", Value: cl.cfg.UserAgent},
		}
	})
	if err == nil {
		cl.h2OK.Store(true)
		cl.h2Fails.Store(0)
		return s, nil
	}
	var de *dialError
	if errors.As(err, &de) || errors.Is(err, ErrNoAnswer) {
		n := cl.h2Fails.Add(1)
		logf("CONNECT %s over HTTP/2: %v after %v (%d in a row); trying HTTP/1.1", target, err, time.Since(t0).Round(time.Millisecond), n)
		if n >= 2 {
			// HTTP/2 does not work with this proxy (or from here): the next ones go the other way too, for a while.
			logf("HTTP/2 to the proxy is not used for %v", h2Retry)
			cl.h2Down.Store(time.Now().UnixNano())
		}
		// (The caller's time may be gone; HTTP/1.1 then gets what is left, or none.)
		return cl.dialH1(ctx, target)
	}
	logf("CONNECT %s over HTTP/2: %v", target, err)
	return nil, err
}

// probeH2 looks, in the background, whether HTTP/2 works now, and goes back to it when it does.
func (cl *Client) probeH2() {
	if !cl.probing.CompareAndSwap(false, true) {
		return
	}
	go func() {
		defer cl.probing.Store(false)
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		c, err := cl.dial(ctx, false)
		if err != nil {
			cl.h2Down.Store(time.Now().UnixNano())
			return
		}
		c.fail(errors.New("probe"))
		logf("HTTP/2 to the proxy works again")
		cl.h2Down.Store(0)
	}()
}

// dialH1 opens a connection to target with an HTTP/1.1 CONNECT through the proxy.
func (cl *Client) dialH1(ctx context.Context, target string) (net.Conn, error) {
	var last error
	t0 := time.Now()
	for attempt := 0; attempt < 2; attempt++ {
		token := cl.auth.token()
		c, err := cl.connectH1(ctx, target, token)
		if err == nil {
			logf("HTTP/1.1 CONNECT %s: 200 after %v", target, time.Since(t0).Round(time.Millisecond))
			return &tracedConn{Conn: c, target: target, t0: time.Now()}, nil
		}
		last = err
		var se *StatusError
		if !(errors.As(err, &se) && (se.Code == 401 || se.Code == 403 || se.Code == 407) && cl.auth.token() != token) {
			break
		}
	}
	logf("HTTP/1.1 CONNECT %s: %v (after %v)", target, last, time.Since(t0).Round(time.Millisecond))
	return nil, last
}

// tracedConn is a tunnel through the proxy that says in the log how it went: when the first bytes came back, how it ended, how
// much went each way. (To see where a site is cut: the proxy, or the site behind it.)
type tracedConn struct {
	net.Conn
	target   string
	t0       time.Time
	up, down atomic.Int64
	first    atomic.Bool
	done     sync.Once
}

func (c *tracedConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if n > 0 {
		c.down.Add(int64(n))
		if c.first.CompareAndSwap(false, true) {
			logf("tunnel %s: first bytes after %v", c.target, time.Since(c.t0).Round(time.Millisecond))
		}
	}
	if err != nil {
		c.end("read: " + err.Error())
	}
	return n, err
}

func (c *tracedConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.up.Add(int64(n))
	if err != nil {
		c.end("write: " + err.Error())
	}
	return n, err
}

func (c *tracedConn) Close() error {
	c.end("closed here")
	return c.Conn.Close()
}

func (c *tracedConn) end(why string) {
	c.done.Do(func() {
		logf("tunnel %s ended (%s) after %v: %d bytes sent, %d received", c.target, why,
			time.Since(c.t0).Round(time.Millisecond), c.up.Load(), c.down.Load())
	})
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
		var se *StatusError
		if err == nil || errors.As(err, &se) {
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
	for _, hc := range cl.warm {
		if time.Since(hc.at) > warmMaxAge {
			_ = hc.raw.Close()
		}
	}
	return got
}

// warmUp makes connections ready in the background, up to [warmTarget].
func (cl *Client) warmUp() {
	cl.warmMu.Lock()
	n := warmTarget - len(cl.warm) - cl.warming
	if cl.closed || n <= 0 {
		cl.warmMu.Unlock()
		return
	}
	cl.warming += n
	cl.warmMu.Unlock()
	for i := 0; i < n; i++ {
		go func() {
			hc, err := cl.openH1(context.Background())
			cl.warmMu.Lock()
			cl.warming--
			if err != nil || cl.closed {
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
	var d net.Dialer
	raw, err := d.DialContext(dctx, "tcp", cl.authority())
	if err != nil {
		return nil, &dialError{"tcp", err}
	}
	if t, ok := raw.(*net.TCPConn); ok {
		_ = t.SetNoDelay(true)
		_ = t.SetKeepAlive(true)
		_ = t.SetKeepAlivePeriod(20 * time.Second)
	}
	var nc net.Conn = raw
	if cl.cfg.Frag {
		nc = &fragConn{Conn: raw}
	}
	if dl, ok := dctx.Deadline(); ok {
		_ = raw.SetDeadline(dl)
	}
	tc, err := cl.handshake(dctx, nc, []string{"http/1.1"})
	if err != nil {
		_ = raw.Close()
		return nil, &dialError{"tls", err}
	}
	_ = raw.SetDeadline(time.Time{})
	return &h1conn{raw: raw, tc: tc, at: time.Now()}, nil
}

// connectOn sends the CONNECT for target on a connection that is ready and reads the answer.
func (cl *Client) connectOn(ctx context.Context, hc *h1conn, target, token string) (net.Conn, error) {
	raw, tc := hc.raw, hc.tc
	dl := time.Now().Add(15 * time.Second)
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
	if resp.StatusCode != 200 {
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

func (cl *Client) authority() string {
	return net.JoinHostPort(cl.cfg.Host, strconv.Itoa(cl.cfg.Port))
}

// open runs a request on a connection of p, with the current pass, and again with a newer one when the proxy refused the
// pass and the file has one, or on another connection when this one cannot take it.
func (cl *Client) open(ctx context.Context, p *pool, fields func(token string) []hpack.HeaderField) (*stream, error) {
	var last error
	for attempt := 0; attempt < 4; attempt++ {
		c, err := p.acquire(ctx)
		if err != nil {
			return nil, err
		}
		token := cl.auth.token()
		s, err := c.open(ctx, fields(token))
		if err == nil {
			return s, nil
		}
		last = err
		var se *StatusError
		switch {
		case errors.As(err, &se) && (se.Code == 401 || se.Code == 403 || se.Code == 407):
			if cl.auth.token() == token {
				return nil, err
			}
		case errors.Is(err, ErrBusy) || !c.alive():
		default:
			return nil, err
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}
	return nil, last
}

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

// ---------------------------------------------------------------- the pool

// pool keeps connections to the proxy and gives out the one with the fewest streams, opening another (up to max) when every
// one has [spread] streams, so that a few downloads each have a connection and the proxy's own congestion control to themselves.
type pool struct {
	cl          *Client
	max         int
	spread      int
	needConnect bool

	dialMu sync.Mutex
	mu     sync.Mutex
	conns  []*conn
	closed bool
}

func (p *pool) close() {
	p.mu.Lock()
	p.closed = true
	conns := p.conns
	p.conns = nil
	p.mu.Unlock()
	for _, c := range conns {
		c.fail(errors.New("closed"))
	}
}

// best is the connection with the fewest streams among those that take one and have fewer than limit (limit 0: any).
func (p *pool) best(limit int) *conn {
	p.mu.Lock()
	defer p.mu.Unlock()
	live := p.conns[:0]
	var best *conn
	bestLoad := 0
	for _, c := range p.conns {
		if !c.alive() {
			continue
		}
		live = append(live, c)
		if !c.usable(p.needConnect) {
			continue
		}
		l := c.load()
		if limit > 0 && l >= limit {
			continue
		}
		if best == nil || l < bestLoad {
			best, bestLoad = c, l
		}
	}
	p.conns = live
	return best
}

func (p *pool) acquire(ctx context.Context) (*conn, error) {
	if c := p.best(p.spread); c != nil {
		return c, nil
	}
	p.dialMu.Lock()
	defer p.dialMu.Unlock()
	if c := p.best(p.spread); c != nil {
		return c, nil
	}
	if !p.needConnect && p.cl.h2Down.Load() != 0 {
		// Found not to work while this one waited for its turn.
		return nil, &dialError{"h2", errors.New("HTTP/2 to the proxy does not work")}
	}
	p.mu.Lock()
	full := len(p.conns) >= p.max
	p.mu.Unlock()
	if full {
		if c := p.best(0); c != nil {
			return c, nil
		}
	}
	c, err := p.cl.dial(ctx, p.needConnect)
	if err != nil {
		return nil, err
	}
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		c.fail(errors.New("closed"))
		return nil, errors.New("closed")
	}
	p.conns = append(p.conns, c)
	p.mu.Unlock()
	return c, nil
}

// dial connects to the proxy, does TLS with the hello of Firefox and runs HTTP/2.
func (cl *Client) dial(ctx context.Context, needConnect bool) (*conn, error) {
	t0 := time.Now()
	dctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	var d net.Dialer
	raw, err := d.DialContext(dctx, "tcp", cl.authority())
	if err != nil {
		return nil, &dialError{"tcp", err}
	}
	if t, ok := raw.(*net.TCPConn); ok {
		_ = t.SetNoDelay(true)
		_ = t.SetKeepAlive(true)
		_ = t.SetKeepAlivePeriod(20 * time.Second)
	}
	var nc net.Conn = raw
	if cl.cfg.Frag {
		nc = &fragConn{Conn: raw}
	}
	// (A handshake that is not finished in time is cut by the deadline: the context alone does not stop a read.)
	if dl, ok := dctx.Deadline(); ok {
		_ = raw.SetDeadline(dl)
	}
	tc, err := cl.handshake(dctx, nc, []string{"h2"})
	if err != nil {
		_ = raw.Close()
		return nil, &dialError{"tls", err}
	}
	tTLS := time.Since(t0)
	_ = raw.SetDeadline(time.Time{})
	c, err := newConn(tc)
	if err != nil {
		_ = raw.Close()
		return nil, &dialError{"preface", err}
	}
	rctx, rcancel := context.WithTimeout(dctx, 4*time.Second)
	defer rcancel()
	if err := c.waitReady(rctx); err != nil {
		c.fail(err)
		return nil, &dialError{"settings", err}
	}
	if needConnect && !c.connectOK {
		c.fail(ErrNoConnectProtocol)
		return nil, ErrNoConnectProtocol
	}
	logf("HTTP/2 to the proxy is up (TLS %v, settings %v, extended CONNECT %v)", tTLS.Round(time.Millisecond), time.Since(t0).Round(time.Millisecond), c.connectOK)
	return c, nil
}

// handshake does TLS with the hello of Firefox, asking for [alpn].
func (cl *Client) handshake(ctx context.Context, nc net.Conn, alpn []string) (net.Conn, error) {
	uc := utls.UClient(nc, &utls.Config{ServerName: cl.cfg.Host, InsecureSkipVerify: cl.cfg.Insecure}, utls.HelloCustom)
	spec, err := utls.UTLSIdToSpec(utls.HelloFirefox_Auto)
	if err != nil {
		return nil, err
	}
	for _, e := range spec.Extensions {
		if a, ok := e.(*utls.ALPNExtension); ok {
			a.AlpnProtocols = alpn
		}
	}
	if err := uc.ApplyPreset(&spec); err != nil {
		return nil, err
	}
	if err := uc.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if p := uc.ConnectionState().NegotiatedProtocol; p != alpn[0] {
		return nil, fmt.Errorf("the proxy did not take %s (it chose %q)", alpn[0], p)
	}
	return uc, nil
}

// fragConn writes the first thing written to it (the hello of TLS) as two records that are sent apart, so that a filter that
// reads the name in the first packet finds only the start of the hello.
type fragConn struct {
	net.Conn
	once sync.Once
}

func (f *fragConn) Write(b []byte) (int, error) {
	first := false
	f.once.Do(func() { first = true })
	if !first || len(b) < 10 || b[0] != 0x16 {
		return f.Conn.Write(b)
	}
	body := b[5:]
	cut := len(body) / 2
	if cut > 40 {
		cut = 40
	}
	if cut < 1 {
		return f.Conn.Write(b)
	}
	rec := func(part []byte) []byte {
		out := make([]byte, 0, 5+len(part))
		out = append(out, b[0], b[1], b[2], byte(len(part)>>8), byte(len(part)))
		return append(out, part...)
	}
	if _, err := f.Conn.Write(rec(body[:cut])); err != nil {
		return 0, err
	}
	time.Sleep(15 * time.Millisecond)
	if _, err := f.Conn.Write(rec(body[cut:])); err != nil {
		return 0, err
	}
	return len(b), nil
}
