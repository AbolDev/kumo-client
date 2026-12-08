// Package mozilla carries TCP and UDP through the proxy of Mozilla (the one the Firefox browser's VPN uses): a few HTTP/2
// connections that are shared by many streams, a CONNECT for each TCP connection and a CONNECT-UDP (RFC 9298, over the
// extended CONNECT of RFC 8441) for each UDP flow. The proof of the account is a pass (a JWT) sent as a Bearer; it is read
// again from a file when the file changes, so a renewed pass is used by the next stream with no reconnection.
//
// This file is the HTTP/2 client. It is written on the framer of golang.org/x/net/http2 because the transport of that
// package cannot send the :protocol pseudo-header of the extended CONNECT, and because UDP is better on connections of its own.
package mozilla

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

const (
	// streamWindow and connWindow are the receive windows that are offered. Bytes are acknowledged as the program reads them,
	// so a stream nobody reads stops its own sender and nothing else.
	streamWindow = 1 << 20
	connWindow   = 16 << 20
	// maxFrame is the largest frame this client takes.
	maxFrame = 64 << 10

	pingEvery  = 10 * time.Second
	deadAfter  = 30 * time.Second
	idleClose  = 2 * time.Minute
	writeLimit = 20 * time.Second
	// headLimit is how long the proxy has to answer a CONNECT (it answers when it has reached the destination).
	headLimit = 7 * time.Second
)

var (
	// ErrBusy is a connection that has no stream to give now.
	ErrBusy = errors.New("the connection has no free stream")
	// ErrNoConnectProtocol is a server that does not take the extended CONNECT (no CONNECT-UDP).
	ErrNoConnectProtocol = errors.New("the proxy does not offer the extended CONNECT")
	errIdle              = errors.New("the connection was not used")
	// ErrNoAnswer is a CONNECT the proxy did not answer in time.
	ErrNoAnswer = errors.New("the proxy did not answer the CONNECT")
)

// StatusError is an answer other than 200 to a CONNECT.
type StatusError struct{ Code int }

func (e *StatusError) Error() string { return fmt.Sprintf("the proxy answered %d", e.Code) }

// conn is one HTTP/2 connection to the proxy.
type conn struct {
	nc net.Conn
	fr *http2.Framer

	// wmu orders what is written: the HPACK state needs one order, and a frame is written whole.
	wmu    sync.Mutex
	enc    *hpack.Encoder
	encBuf bytes.Buffer
	nextID uint32

	mu         sync.Mutex
	cond       *sync.Cond
	streams    map[uint32]*stream
	connWin    int64
	initWin    int64
	frameLimit int
	maxStreams int
	connectOK  bool
	draining   bool
	err        error
	recvDebt   int64
	idleSince  time.Time

	traced    int // frames noted in the log, the first ones of a connection
	lastRead  atomic.Int64
	ready     chan struct{}
	readyOnce sync.Once
	done      chan struct{}
}

// newConn runs HTTP/2 on nc: the preface and the settings are sent and the loops started. Use waitReady before streams.
func newConn(nc net.Conn) (*conn, error) {
	c := &conn{
		nc:         nc,
		fr:         http2.NewFramer(nc, nc),
		nextID:     1,
		streams:    map[uint32]*stream{},
		connWin:    65535,
		initWin:    65535,
		frameLimit: 16384,
		maxStreams: 100,
		idleSince:  time.Now(),
		ready:      make(chan struct{}),
		done:       make(chan struct{}),
	}
	c.cond = sync.NewCond(&c.mu)
	c.enc = hpack.NewEncoder(&c.encBuf)
	// No dynamic table: every request names its fields in full. (The proxy answered the first CONNECT of a connection and none of
	// the next ones, as if it lost track of the table.)
	c.enc.SetMaxDynamicTableSizeLimit(0)
	c.enc.SetMaxDynamicTableSize(0)
	c.fr.ReadMetaHeaders = hpack.NewDecoder(4096, nil)
	c.fr.MaxHeaderListSize = 64 << 10
	c.fr.SetMaxReadFrameSize(maxFrame)
	c.lastRead.Store(time.Now().UnixNano())
	_ = nc.SetWriteDeadline(time.Now().Add(writeLimit))
	if _, err := io.WriteString(nc, http2.ClientPreface); err != nil {
		return nil, err
	}
	if err := c.fr.WriteSettings(
		http2.Setting{ID: http2.SettingEnablePush, Val: 0},
		http2.Setting{ID: http2.SettingInitialWindowSize, Val: streamWindow},
		http2.Setting{ID: http2.SettingMaxFrameSize, Val: maxFrame},
	); err != nil {
		return nil, err
	}
	if err := c.fr.WriteWindowUpdate(0, connWindow-65535); err != nil {
		return nil, err
	}
	go c.readLoop()
	go c.keepAlive()
	return c, nil
}

// waitReady waits for the settings of the server.
func (c *conn) waitReady(ctx context.Context) error {
	select {
	case <-c.ready:
		return nil
	case <-c.done:
		return c.failure()
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (c *conn) failure() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err == nil {
		return errors.New("the connection ended")
	}
	return c.err
}

// fail ends the connection and every stream on it.
func (c *conn) fail(err error) {
	c.mu.Lock()
	if c.err != nil {
		c.mu.Unlock()
		return
	}
	c.err = err
	c.mu.Unlock()
	close(c.done)
	_ = c.nc.Close()
	c.cond.Broadcast()
}

func (c *conn) alive() bool {
	select {
	case <-c.done:
		return false
	default:
		return true
	}
}

// load is the number of streams; usable says whether a new one may be opened.
func (c *conn) load() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.streams)
}

func (c *conn) usable(needConnect bool) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.err == nil && !c.draining && len(c.streams) < c.maxStreams && (!needConnect || c.connectOK)
}

// write runs fn with the connection to itself; an error ends the connection.
func (c *conn) write(fn func() error) error {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	_ = c.nc.SetWriteDeadline(time.Now().Add(writeLimit))
	err := fn()
	if err != nil {
		c.fail(err)
	}
	return err
}

func (c *conn) keepAlive() {
	t := time.NewTicker(pingEvery)
	defer t.Stop()
	for {
		select {
		case <-c.done:
			return
		case <-t.C:
		}
		if time.Since(time.Unix(0, c.lastRead.Load())) > deadAfter {
			c.fail(errors.New("the proxy is silent"))
			return
		}
		c.mu.Lock()
		idle := len(c.streams) == 0 && time.Since(c.idleSince) > idleClose
		c.mu.Unlock()
		if idle {
			c.fail(errIdle)
			return
		}
		_ = c.write(func() error { return c.fr.WritePing(false, [8]byte{'k', 'u', 'm', 'o'}) })
	}
}

func (c *conn) readLoop() {
	for {
		f, err := c.fr.ReadFrame()
		if err != nil {
			var se http2.StreamError
			if errors.As(err, &se) {
				c.endStream(se.StreamID, fmt.Errorf("stream error: %v", se.Code))
				continue
			}
			c.fail(err)
			return
		}
		c.lastRead.Store(time.Now().UnixNano())
		if c.traced < 30 {
			c.traced++
			switch tf := f.(type) {
			case *http2.MetaHeadersFrame:
				logf("h2 <- HEADERS stream %d status %q (%d fields)", tf.StreamID, tf.PseudoValue("status"), len(tf.Fields))
			case *http2.GoAwayFrame:
				logf("h2 <- GOAWAY last %d code %v", tf.LastStreamID, tf.ErrCode)
			case *http2.RSTStreamFrame:
				logf("h2 <- RST_STREAM stream %d code %v", tf.StreamID, tf.ErrCode)
			case *http2.DataFrame:
				logf("h2 <- DATA stream %d %d bytes", tf.StreamID, len(tf.Data()))
			default:
				logf("h2 <- %v", f.Header().Type)
			}
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if f.IsAck() {
				continue
			}
			c.applySettings(f)
			if c.write(c.fr.WriteSettingsAck) != nil {
				return
			}
		case *http2.MetaHeadersFrame:
			c.mu.Lock()
			if s := c.streams[f.StreamID]; s != nil {
				if !s.gotHead {
					s.gotHead = true
					_, _ = fmt.Sscanf(f.PseudoValue("status"), "%d", &s.status)
					close(s.headC)
				}
				if f.StreamEnded() {
					s.remoteEnd = true
				}
			}
			c.mu.Unlock()
			c.cond.Broadcast()
		case *http2.DataFrame:
			data := f.Data()
			c.mu.Lock()
			s := c.streams[f.StreamID]
			if s != nil && !s.closed {
				s.buf.Write(data)
				if f.StreamEnded() {
					s.remoteEnd = true
				}
				c.mu.Unlock()
				c.cond.Broadcast()
			} else {
				c.mu.Unlock()
				// Nobody will read it: the window is still given back, or the other streams would be starved.
				c.credit(nil, len(data))
			}
		case *http2.WindowUpdateFrame:
			c.mu.Lock()
			if f.StreamID == 0 {
				c.connWin += int64(f.Increment)
			} else if s := c.streams[f.StreamID]; s != nil {
				s.sendWin += int64(f.Increment)
			}
			c.mu.Unlock()
			c.cond.Broadcast()
		case *http2.PingFrame:
			if !f.IsAck() {
				data := f.Data
				if c.write(func() error { return c.fr.WritePing(true, data) }) != nil {
					return
				}
			}
		case *http2.RSTStreamFrame:
			c.endStream(f.StreamID, fmt.Errorf("the proxy reset the stream: %v", f.ErrCode))
		case *http2.GoAwayFrame:
			c.mu.Lock()
			c.draining = true
			for id, s := range c.streams {
				if id > f.LastStreamID && s.err == nil {
					s.err = errors.New("the proxy is going away")
				}
			}
			c.mu.Unlock()
			c.cond.Broadcast()
		}
	}
}

func (c *conn) applySettings(f *http2.SettingsFrame) {
	c.mu.Lock()
	_ = f.ForeachSetting(func(s http2.Setting) error {
		logf("h2 setting of the proxy: %v", s)
		switch s.ID {
		case http2.SettingMaxConcurrentStreams:
			c.maxStreams = int(s.Val)
		case http2.SettingInitialWindowSize:
			delta := int64(s.Val) - c.initWin
			c.initWin = int64(s.Val)
			for _, st := range c.streams {
				st.sendWin += delta
			}
		case http2.SettingMaxFrameSize:
			c.frameLimit = int(s.Val)
		case http2.SettingEnableConnectProtocol:
			c.connectOK = s.Val == 1
		}
		return nil
	})
	c.mu.Unlock()
	c.readyOnce.Do(func() { close(c.ready) })
	c.cond.Broadcast()
}

// endStream ends a stream with err (from the server).
func (c *conn) endStream(id uint32, err error) {
	c.mu.Lock()
	if s := c.streams[id]; s != nil {
		if s.err == nil {
			s.err = err
		}
		if !s.gotHead {
			s.gotHead = true
			close(s.headC)
		}
		c.removeLocked(s)
	}
	c.mu.Unlock()
	c.cond.Broadcast()
}

func (c *conn) removeLocked(s *stream) {
	if _, ok := c.streams[s.id]; ok {
		delete(c.streams, s.id)
		if len(c.streams) == 0 {
			c.idleSince = time.Now()
		}
	}
}

// credit tells the server that n received bytes (of stream s, when there is one) were taken.
func (c *conn) credit(s *stream, n int) {
	var sid uint32
	var sInc, cInc int64
	c.mu.Lock()
	c.recvDebt += int64(n)
	if c.recvDebt >= 64<<10 {
		cInc, c.recvDebt = c.recvDebt, 0
	}
	if s != nil && !s.remoteEnd && !s.closed {
		s.debt += int64(n)
		if s.debt >= streamWindow/4 {
			sInc, s.debt = s.debt, 0
			sid = s.id
		}
	}
	c.mu.Unlock()
	if cInc == 0 && sInc == 0 {
		return
	}
	_ = c.write(func() error {
		if cInc > 0 {
			if err := c.fr.WriteWindowUpdate(0, uint32(cInc)); err != nil {
				return err
			}
		}
		if sInc > 0 {
			return c.fr.WriteWindowUpdate(sid, uint32(sInc))
		}
		return nil
	})
}

// open sends a request and waits for its answer: a stream whose answer is 200 is the tunnel.
func (c *conn) open(ctx context.Context, fields []hpack.HeaderField) (*stream, error) {
	c.mu.Lock()
	if c.err != nil {
		err := c.err
		c.mu.Unlock()
		return nil, err
	}
	if c.draining || len(c.streams) >= c.maxStreams {
		c.mu.Unlock()
		return nil, ErrBusy
	}
	c.mu.Unlock()
	s := &stream{c: c, headC: make(chan struct{})}
	err := c.write(func() error {
		c.mu.Lock()
		s.id = c.nextID
		c.nextID += 2
		s.sendWin = c.initWin
		c.streams[s.id] = s
		c.mu.Unlock()
		c.encBuf.Reset()
		for _, hf := range fields {
			if err := c.enc.WriteField(hf); err != nil {
				return err
			}
		}
		return c.fr.WriteHeaders(http2.HeadersFrameParam{StreamID: s.id, BlockFragment: c.encBuf.Bytes(), EndHeaders: true})
	})
	if err != nil {
		return nil, err
	}
	answer := time.NewTimer(headLimit)
	defer answer.Stop()
	select {
	case <-s.headC:
	case <-ctx.Done():
		_ = s.Close()
		return nil, ctx.Err()
	case <-answer.C:
		_ = s.Close()
		return nil, ErrNoAnswer
	case <-c.done:
		return nil, c.failure()
	}
	c.mu.Lock()
	status, serr := s.status, s.err
	c.mu.Unlock()
	if serr != nil {
		return nil, serr
	}
	if status != 200 {
		_ = s.Close()
		return nil, &StatusError{Code: status}
	}
	return s, nil
}

// stream is one request and its answer, and (once the answer is 200) a byte stream both ways.
type stream struct {
	c     *conn
	id    uint32
	headC chan struct{}

	// Under c.mu.
	buf       bytes.Buffer
	sendWin   int64
	gotHead   bool
	status    int
	remoteEnd bool
	localEnd  bool
	closed    bool
	err       error
	debt      int64
	rdl, wdl  time.Time

	wmu sync.Mutex
}

type timeoutError struct{}

func (timeoutError) Error() string   { return "i/o timeout" }
func (timeoutError) Timeout() bool   { return true }
func (timeoutError) Temporary() bool { return true }

func (s *stream) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	c := s.c
	c.mu.Lock()
	for {
		if s.buf.Len() > 0 {
			n, _ := s.buf.Read(p)
			c.mu.Unlock()
			c.credit(s, n)
			return n, nil
		}
		switch {
		case s.err != nil:
			err := s.err
			c.mu.Unlock()
			return 0, err
		case s.remoteEnd:
			c.mu.Unlock()
			return 0, io.EOF
		case s.closed:
			c.mu.Unlock()
			return 0, net.ErrClosed
		case c.err != nil:
			err := c.err
			c.mu.Unlock()
			return 0, err
		case !s.rdl.IsZero() && !time.Now().Before(s.rdl):
			c.mu.Unlock()
			return 0, timeoutError{}
		}
		c.cond.Wait()
	}
}

func (s *stream) Write(p []byte) (int, error) {
	s.wmu.Lock()
	defer s.wmu.Unlock()
	c := s.c
	done := 0
	for done < len(p) {
		c.mu.Lock()
		for {
			if s.err != nil || s.closed || s.localEnd || c.err != nil || (!s.wdl.IsZero() && !time.Now().Before(s.wdl)) {
				break
			}
			if s.sendWin > 0 && c.connWin > 0 {
				break
			}
			c.cond.Wait()
		}
		var err error
		switch {
		case s.err != nil:
			err = s.err
		case s.closed || s.localEnd:
			err = net.ErrClosed
		case c.err != nil:
			err = c.err
		case !s.wdl.IsZero() && !time.Now().Before(s.wdl):
			err = timeoutError{}
		}
		if err != nil {
			c.mu.Unlock()
			return done, err
		}
		n := min(len(p)-done, c.frameLimit, int(s.sendWin), int(min(c.connWin, 1<<30)))
		s.sendWin -= int64(n)
		c.connWin -= int64(n)
		c.mu.Unlock()
		chunk := p[done : done+n]
		if err := c.write(func() error { return c.fr.WriteData(s.id, false, chunk) }); err != nil {
			return done, err
		}
		done += n
	}
	return done, nil
}

// CloseWrite says that nothing more will be sent; what the server sends is still read.
func (s *stream) CloseWrite() error {
	c := s.c
	c.mu.Lock()
	if s.localEnd || s.closed {
		c.mu.Unlock()
		return nil
	}
	s.localEnd = true
	c.mu.Unlock()
	return c.write(func() error { return c.fr.WriteData(s.id, true, nil) })
}

func (s *stream) Close() error {
	c := s.c
	c.mu.Lock()
	if s.closed {
		c.mu.Unlock()
		return nil
	}
	s.closed = true
	clean := s.remoteEnd && s.localEnd
	c.removeLocked(s)
	c.mu.Unlock()
	c.cond.Broadcast()
	if clean || !c.alive() {
		return nil
	}
	return c.write(func() error { return c.fr.WriteRSTStream(s.id, http2.ErrCodeCancel) })
}

func (s *stream) LocalAddr() net.Addr  { return s.c.nc.LocalAddr() }
func (s *stream) RemoteAddr() net.Addr { return s.c.nc.RemoteAddr() }

func (s *stream) SetDeadline(t time.Time) error {
	_ = s.SetReadDeadline(t)
	return s.SetWriteDeadline(t)
}

func (s *stream) SetReadDeadline(t time.Time) error {
	s.c.mu.Lock()
	s.rdl = t
	s.c.mu.Unlock()
	s.wake(t)
	return nil
}

func (s *stream) SetWriteDeadline(t time.Time) error {
	s.c.mu.Lock()
	s.wdl = t
	s.c.mu.Unlock()
	s.wake(t)
	return nil
}

// wake makes the waiters look at their deadline when it comes.
func (s *stream) wake(t time.Time) {
	s.c.cond.Broadcast()
	if !t.IsZero() {
		time.AfterFunc(time.Until(t)+time.Millisecond, s.c.cond.Broadcast)
	}
}

var _ net.Conn = (*stream)(nil)
