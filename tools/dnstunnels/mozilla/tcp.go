package mozilla

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/http2"
)

// TCP through the proxy over HTTP/2: one TLS connection carries every TCP connection, each as a CONNECT stream. The HTTP/2 is the
// client of golang.org/x/net/http2 (the one of Go's own HTTP), whose flow control and framing are the proven ones; a stream that
// the proxy does not answer in time is given up, and a connection the network stopped carrying is found by its PINGs and made
// again, while the tunnels on it fail at once instead of waiting.

const (
	// answerLimit is how long the proxy has to answer a CONNECT (it answers when it has reached the destination).
	answerLimit = 10 * time.Second

	// streamWindow is how much a destination may send on one tunnel ahead of what was read here. Every tunnel shares the one
	// connection, so the answer to a new one comes behind all of it: a larger window makes a new page wait behind a download.
	streamWindow = 1 << 20

	// The keepalive: a PING this often, answered within pingWait; one that is not answered (with nothing else coming meanwhile) is
	// followed by another after pingRetry, and two in a row end the connection.
	pingEvery = 10 * time.Second
	pingWait  = 5 * time.Second
	pingRetry = time.Second

	// sessionIdle closes a connection that has had no tunnel for this long: nothing is kept open (and woken by PINGs) for nothing.
	sessionIdle = 3 * time.Minute

	// stuckAfter is how many CONNECTs in a row a connection may leave unanswered before it is made again.
	stuckAfter = 3
)

// h2Session is one HTTP/2 connection to the proxy.
type h2Session struct {
	cc       *http2.ClientConn
	tc       net.Conn
	wc       *watchConn
	opened   time.Time
	dead     atomic.Bool
	stop     context.CancelFunc
	unanswer atomic.Int32 // CONNECTs in a row it did not answer
	idleFrom atomic.Int64 // unix nanoseconds since it has had no stream (0 while it has some)
	once     sync.Once
}

// dialH2 connects to the proxy and starts HTTP/2 on the connection.
func (cl *Client) dialH2(ctx context.Context) (*h2Session, error) {
	t0 := time.Now()
	dctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	tc, wc, err := cl.dialTLS(dctx, alpnH2)
	if err != nil {
		return nil, err
	}
	tr, err := http2.ConfigureTransports(&http.Transport{HTTP2: &http.HTTP2Config{MaxReceiveBufferPerStream: streamWindow}})
	if err != nil {
		_ = tc.Close()
		return nil, err
	}
	// A new tunnel waits for a free stream when the proxy's limit of streams is reached, instead of failing as if the connection
	// were gone.
	tr.StrictMaxConcurrentStreams = true
	tr.ReadIdleTimeout = 30 * time.Second
	tr.PingTimeout = 15 * time.Second
	tr.WriteByteTimeout = 30 * time.Second
	cc, err := tr.NewClientConn(tc)
	if err != nil {
		_ = tc.Close()
		return nil, &dialError{"h2", err}
	}
	kctx, stop := context.WithCancel(context.Background())
	s := &h2Session{cc: cc, tc: tc, wc: wc, opened: time.Now(), stop: stop}
	s.idleFrom.Store(time.Now().UnixNano())
	go s.keepAlive(kctx)
	logf("HTTP/2 to the proxy is up after %v", time.Since(t0).Round(time.Millisecond))
	return s, nil
}

// usable says whether the connection can take a new tunnel.
func (s *h2Session) usable() bool {
	if s.dead.Load() {
		return false
	}
	st := s.cc.State()
	return !st.Closed && !st.Closing
}

func (s *h2Session) close(why string) {
	s.once.Do(func() {
		s.dead.Store(true)
		s.stop()
		_ = s.cc.Close()
		_ = s.tc.Close()
		if why != "" {
			logf("HTTP/2 connection to the proxy closed after %v: %s", time.Since(s.opened).Round(time.Second), why)
		}
	})
}

// keepAlive PINGs the connection, so that one the network stopped carrying (some cut a connection every minute or so) is found
// quickly, and closes it when it has had no tunnel for a while.
func (s *h2Session) keepAlive(ctx context.Context) {
	timer := time.NewTimer(pingEvery)
	defer timer.Stop()
	misses := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}
		st := s.cc.State()
		if st.Closed {
			s.close("")
			return
		}
		if st.StreamsActive == 0 && st.StreamsPending == 0 {
			if from := s.idleFrom.Load(); from == 0 {
				s.idleFrom.Store(time.Now().UnixNano())
			} else if time.Since(time.Unix(0, from)) > sessionIdle {
				s.close("no tunnel for a while")
				return
			}
		} else {
			s.idleFrom.Store(0)
		}
		sent := time.Now()
		pctx, cancel := context.WithTimeout(ctx, pingWait)
		err := s.cc.Ping(pctx)
		cancel()
		if err == nil {
			misses = 0
			timer.Reset(pingEvery)
			continue
		}
		if ctx.Err() != nil {
			return
		}
		if !s.cc.State().Closed && (s.wc.readSince(sent) || s.wc.uploading()) {
			// Busy, not dead: bytes came while the PING waited, or it waits behind an upload.
			misses = 0
			timer.Reset(pingEvery)
			continue
		}
		if misses++; misses < 2 && !s.cc.State().Closed {
			timer.Reset(pingRetry)
			continue
		}
		s.close("the proxy does not answer (" + err.Error() + ")")
		return
	}
}

// open asks the proxy for a tunnel to target.
func (s *h2Session) open(ctx context.Context, target, token, ua string) (net.Conn, error) {
	body := newPipe(64 << 10)
	rctx, cancel := context.WithCancel(context.Background())
	req, err := http.NewRequestWithContext(rctx, http.MethodConnect, "https://"+target, body)
	if err != nil {
		cancel()
		return nil, err
	}
	req.Host = target
	req.Header.Set("Proxy-Authorization", "Bearer "+token)
	req.Header.Set("User-Agent", ua)
	type result struct {
		resp *http.Response
		err  error
	}
	got := make(chan result, 1)
	go func() {
		resp, err := s.cc.RoundTrip(req)
		got <- result{resp, err}
	}()
	giveUp := func() {
		cancel()
		body.fail(io.ErrClosedPipe)
		go func() {
			if r := <-got; r.resp != nil {
				_ = r.resp.Body.Close()
			}
		}()
	}
	limit := time.NewTimer(answerLimit)
	defer limit.Stop()
	var r result
	select {
	case r = <-got:
	case <-ctx.Done():
		giveUp()
		return nil, ctx.Err()
	case <-limit.C:
		giveUp()
		return nil, ErrNoAnswer
	}
	if r.err != nil {
		cancel()
		body.fail(io.ErrClosedPipe)
		return nil, r.err
	}
	if r.resp.StatusCode < 200 || r.resp.StatusCode > 299 {
		_ = r.resp.Body.Close()
		cancel()
		body.fail(io.ErrClosedPipe)
		return nil, &StatusError{Code: r.resp.StatusCode}
	}
	s.idleFrom.Store(0)
	return &tunnel{rd: r.resp.Body, wr: body, cancel: cancel, local: s.tc.LocalAddr(), remote: s.tc.RemoteAddr()}, nil
}

// connFailure says whether err is the connection's (it is closed, going away or broken) and not the one stream's.
func connFailure(err error) bool {
	var ce http2.ConnectionError
	var ga http2.GoAwayError
	return errors.As(err, &ce) || errors.As(err, &ga) || errors.Is(err, http2.ErrNoCachedConn) ||
		errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, net.ErrClosed)
}

// tunnel is one CONNECT stream as a connection: what is read is the body of the answer, what is written is the body of the request.
type tunnel struct {
	rd            io.ReadCloser
	wr            *pipe
	cancel        context.CancelFunc
	local, remote net.Addr
	once          sync.Once

	dlMu    sync.Mutex
	dlTimer *time.Timer
}

func (t *tunnel) Read(p []byte) (int, error)  { return t.rd.Read(p) }
func (t *tunnel) Write(p []byte) (int, error) { return t.wr.Write(p) }

func (t *tunnel) Close() error {
	t.once.Do(func() {
		t.dlMu.Lock()
		if t.dlTimer != nil {
			t.dlTimer.Stop()
		}
		t.dlMu.Unlock()
		t.wr.fail(net.ErrClosed)
		_ = t.rd.Close()
		t.cancel()
	})
	return nil
}

// CloseWrite says that nothing more will be sent; what the destination sends is still read.
func (t *tunnel) CloseWrite() error {
	t.wr.closeWrite()
	return nil
}

func (t *tunnel) LocalAddr() net.Addr  { return t.local }
func (t *tunnel) RemoteAddr() net.Addr { return t.remote }

// SetDeadline ends the tunnel when the time comes (a stream cannot be woken otherwise); the zero time takes the deadline away.
func (t *tunnel) SetDeadline(when time.Time) error {
	t.dlMu.Lock()
	defer t.dlMu.Unlock()
	if t.dlTimer != nil {
		t.dlTimer.Stop()
		t.dlTimer = nil
	}
	if !when.IsZero() {
		t.dlTimer = time.AfterFunc(time.Until(when), func() { _ = t.Close() })
	}
	return nil
}

func (t *tunnel) SetReadDeadline(when time.Time) error  { return t.SetDeadline(when) }
func (t *tunnel) SetWriteDeadline(when time.Time) error { return t.SetDeadline(when) }

var _ net.Conn = (*tunnel)(nil)

// pipe is the body of a CONNECT request: a ring of bytes that the tunnel writes into and HTTP/2 reads from. A writer may run ahead
// of HTTP/2 by the size of the ring, so that an upload is not held to one hand-over per write.
type pipe struct {
	mu      sync.Mutex
	cond    *sync.Cond
	buf     []byte
	off, n  int
	wclosed bool  // no more writes: a read gives io.EOF once it is empty
	err     error // broken: both ends fail
}

func newPipe(size int) *pipe {
	p := &pipe{buf: make([]byte, size)}
	p.cond = sync.NewCond(&p.mu)
	return p
}

func (p *pipe) Read(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for p.n == 0 && !p.wclosed && p.err == nil {
		p.cond.Wait()
	}
	if p.n == 0 {
		if p.err != nil {
			return 0, p.err
		}
		return 0, io.EOF
	}
	end := min(p.off+p.n, len(p.buf))
	k := copy(b, p.buf[p.off:end])
	p.off = (p.off + k) % len(p.buf)
	p.n -= k
	p.cond.Broadcast()
	return k, nil
}

func (p *pipe) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	done := 0
	for done < len(b) {
		for p.n == len(p.buf) && !p.wclosed && p.err == nil {
			p.cond.Wait()
		}
		if p.err != nil {
			return done, p.err
		}
		if p.wclosed {
			return done, io.ErrClosedPipe
		}
		tail := (p.off + p.n) % len(p.buf)
		room := min(len(p.buf)-p.n, len(p.buf)-tail)
		k := copy(p.buf[tail:tail+room], b[done:])
		p.n += k
		done += k
		p.cond.Broadcast()
	}
	return done, nil
}

// Close is called by HTTP/2 when the stream is over: the writer is told.
func (p *pipe) Close() error {
	p.fail(io.ErrClosedPipe)
	return nil
}

func (p *pipe) closeWrite() {
	p.mu.Lock()
	p.wclosed = true
	p.mu.Unlock()
	p.cond.Broadcast()
}

func (p *pipe) fail(err error) {
	p.mu.Lock()
	if p.err == nil {
		p.err = err
	}
	p.mu.Unlock()
	p.cond.Broadcast()
}
