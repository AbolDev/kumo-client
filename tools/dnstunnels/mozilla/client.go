package mozilla

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"sync"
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

// Client is the pools of connections to the proxy.
type Client struct {
	cfg  Config
	auth *auth
	tcp  *pool
	udp  *pool
}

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

// Close ends every connection.
func (cl *Client) Close() {
	cl.tcp.close()
	cl.udp.close()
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
	return cl.open(ctx, cl.tcp, func(token string) []hpack.HeaderField {
		return []hpack.HeaderField{
			{Name: ":method", Value: "CONNECT"},
			{Name: ":authority", Value: net.JoinHostPort(host, ps)},
			{Name: "proxy-authorization", Value: "Bearer " + token, Sensitive: true},
			{Name: "user-agent", Value: cl.cfg.UserAgent},
		}
	})
}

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
	dctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var d net.Dialer
	raw, err := d.DialContext(dctx, "tcp", cl.authority())
	if err != nil {
		return nil, err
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
	tc, err := cl.handshake(dctx, nc)
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	c, err := newConn(tc)
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	if err := c.waitReady(dctx); err != nil {
		c.fail(err)
		return nil, err
	}
	if needConnect && !c.connectOK {
		c.fail(ErrNoConnectProtocol)
		return nil, ErrNoConnectProtocol
	}
	return c, nil
}

// handshake does TLS with the hello of Firefox, asking for HTTP/2.
func (cl *Client) handshake(ctx context.Context, nc net.Conn) (net.Conn, error) {
	uc := utls.UClient(nc, &utls.Config{ServerName: cl.cfg.Host, InsecureSkipVerify: cl.cfg.Insecure}, utls.HelloCustom)
	spec, err := utls.UTLSIdToSpec(utls.HelloFirefox_Auto)
	if err != nil {
		return nil, err
	}
	for _, e := range spec.Extensions {
		if a, ok := e.(*utls.ALPNExtension); ok {
			a.AlpnProtocols = []string{"h2"}
		}
	}
	if err := uc.ApplyPreset(&spec); err != nil {
		return nil, err
	}
	if err := uc.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if p := uc.ConnectionState().NegotiatedProtocol; p != "h2" {
		return nil, fmt.Errorf("the proxy did not take HTTP/2 (it chose %q)", p)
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
