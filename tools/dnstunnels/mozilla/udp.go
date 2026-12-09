package mozilla

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/http2"
	"golang.org/x/net/http2/hpack"
)

// UDP through the proxy: CONNECT-UDP (RFC 9298) over HTTP/2. Each flow is an extended CONNECT (RFC 8441) whose path names the
// destination; its stream then carries capsules (RFC 9297), each packet the payload of a DATAGRAM capsule with the context 0.
//
// This is a small HTTP/2 client of its own, on the framer of golang.org/x/net/http2: Go's HTTP/2 client cannot send the :protocol
// of the extended CONNECT. It has a connection of its own, apart from the TCP tunnels, so that a download does not delay a call's
// packets. One goroutine writes (HPACK needs one order) and one reads. A packet that cannot be sent now is dropped, as UDP may be,
// instead of waiting behind the others.

const (
	// udpStreamWindow and udpConnWindow are the receive windows offered. Packets are taken as they come (and dropped when the
	// program is slow), so the windows only have to outrun the network.
	udpStreamWindow = 1 << 20
	udpConnWindow   = 16 << 20
	// udpWindowStep is how much is taken before the window is topped up.
	udpWindowStep = 256 << 10
	// udpMaxFrame is the largest frame this client takes.
	udpMaxFrame = 64 << 10

	// maxCapsule bounds a capsule: a UDP packet and the number of its context.
	maxCapsule = 65535 + 16
	// udpReadQueue is how many packets of a flow may wait for the program; more are dropped.
	udpReadQueue = 256

	udpPingEvery = 10 * time.Second
	udpDeadAfter = 30 * time.Second
	udpIdleClose = time.Minute
	udpWriteWait = 15 * time.Second
)

var (
	// ErrBusy is a connection that has no stream to give now.
	ErrBusy = errors.New("the connection has no free stream")
	// ErrNoConnectProtocol is a server that does not take the extended CONNECT (no CONNECT-UDP).
	ErrNoConnectProtocol = errors.New("the proxy does not offer the extended CONNECT")
	errUDPClosed         = errors.New("the UDP connection to the proxy ended")
	errUDPEnded          = errors.New("the proxy ended the UDP flow")
)

// udpConn is one HTTP/2 connection to the proxy that carries CONNECT-UDP streams.
type udpConn struct {
	nc net.Conn
	wc *watchConn
	bw *bufio.Writer
	fr *http2.Framer

	// The writer's alone.
	henc   *hpack.Encoder
	hbuf   bytes.Buffer
	nextID uint32

	ctrl chan func() error
	data chan udpPacket
	done chan struct{}
	once sync.Once

	// The reader's alone.
	connUnacked uint32

	mu         sync.Mutex
	err        error
	streams    map[uint32]*UDPConn
	pending    int
	draining   bool
	idleSince  time.Time
	sendWin    int64 // of the connection
	initWin    int64 // of a new stream (the server's setting)
	maxFrame   int
	maxStreams int
	connectOK  bool
}

type udpPacket struct {
	u       *UDPConn
	capsule []byte
}

// dialUDPConn connects to the proxy and waits for its settings, which must offer the extended CONNECT.
func (cl *Client) dialUDPConn(ctx context.Context) (*udpConn, error) {
	dctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	tc, wc, err := cl.dialTLS(dctx, alpnH2)
	if err != nil {
		return nil, err
	}
	c, err := startUDPConn(dctx, tc, wc)
	if err != nil {
		_ = tc.Close()
		return nil, err
	}
	logf("UDP connection to the proxy is up")
	return c, nil
}

func startUDPConn(ctx context.Context, tc net.Conn, wc *watchConn) (*udpConn, error) {
	bw := bufio.NewWriterSize(tc, 64<<10)
	c := &udpConn{
		nc:         tc,
		wc:         wc,
		bw:         bw,
		fr:         http2.NewFramer(bw, tc),
		nextID:     1,
		ctrl:       make(chan func() error, 256),
		data:       make(chan udpPacket, 1024),
		done:       make(chan struct{}),
		streams:    map[uint32]*UDPConn{},
		idleSince:  time.Now(),
		sendWin:    65535,
		initWin:    65535,
		maxFrame:   16384,
		maxStreams: 100,
	}
	c.henc = hpack.NewEncoder(&c.hbuf)
	c.fr.ReadMetaHeaders = hpack.NewDecoder(4096, nil)
	c.fr.MaxHeaderListSize = 64 << 10
	c.fr.SetMaxReadFrameSize(udpMaxFrame)

	dl, ok := ctx.Deadline()
	if !ok {
		dl = time.Now().Add(udpWriteWait)
	}
	_ = tc.SetDeadline(dl)
	if _, err := io.WriteString(bw, http2.ClientPreface); err != nil {
		return nil, err
	}
	if err := c.fr.WriteSettings(
		http2.Setting{ID: http2.SettingEnablePush, Val: 0},
		http2.Setting{ID: http2.SettingInitialWindowSize, Val: udpStreamWindow},
		http2.Setting{ID: http2.SettingMaxFrameSize, Val: udpMaxFrame},
	); err != nil {
		return nil, err
	}
	if err := c.fr.WriteWindowUpdate(0, udpConnWindow-65535); err != nil {
		return nil, err
	}
	if err := bw.Flush(); err != nil {
		return nil, err
	}
	// The server's first frame is its SETTINGS (RFC 9113, 3.4).
	first, err := c.fr.ReadFrame()
	if err != nil {
		return nil, fmt.Errorf("the settings of the proxy: %w", err)
	}
	settings, ok := first.(*http2.SettingsFrame)
	if !ok || settings.IsAck() {
		return nil, fmt.Errorf("the proxy started with a %s frame", first.Header().Type)
	}
	c.applySettings(settings)
	if !c.connectOK {
		return nil, ErrNoConnectProtocol
	}
	if err := c.fr.WriteSettingsAck(); err != nil {
		return nil, err
	}
	if err := bw.Flush(); err != nil {
		return nil, err
	}
	_ = tc.SetDeadline(time.Time{})
	go c.readLoop()
	go c.writeLoop()
	go c.keepAlive()
	return c, nil
}

func (c *udpConn) applySettings(f *http2.SettingsFrame) {
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = f.ForeachSetting(func(s http2.Setting) error {
		switch s.ID {
		case http2.SettingEnableConnectProtocol:
			c.connectOK = s.Val == 1
		case http2.SettingMaxConcurrentStreams:
			c.maxStreams = int(s.Val)
		case http2.SettingMaxFrameSize:
			c.maxFrame = int(s.Val)
		case http2.SettingInitialWindowSize:
			delta := int64(s.Val) - c.initWin
			c.initWin = int64(s.Val)
			for _, u := range c.streams {
				u.sendWin += delta
			}
		case http2.SettingHeaderTableSize:
			size := s.Val
			// The encoder is the writer's.
			go c.control(func() error {
				c.henc.SetMaxDynamicTableSizeLimit(size)
				return nil
			})
		}
		return nil
	})
}

// control runs fn in the writer; false when the connection ended.
func (c *udpConn) control(fn func() error) bool {
	select {
	case c.ctrl <- fn:
		return true
	case <-c.done:
		return false
	}
}

func (c *udpConn) fail(err error) {
	c.once.Do(func() {
		c.mu.Lock()
		c.err = err
		streams := make([]*UDPConn, 0, len(c.streams))
		for _, u := range c.streams {
			streams = append(streams, u)
		}
		c.streams = map[uint32]*UDPConn{}
		c.mu.Unlock()
		close(c.done)
		_ = c.nc.Close()
		for _, u := range streams {
			u.finish(err)
		}
	})
}

func (c *udpConn) failure() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err == nil {
		return errUDPClosed
	}
	return c.err
}

// usable says whether the connection is alive and takes a new stream.
func (c *udpConn) usable() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.err == nil && !c.draining && len(c.streams)+c.pending < c.maxStreams
}

func (c *udpConn) keepAlive() {
	t := time.NewTicker(udpPingEvery)
	defer t.Stop()
	for {
		select {
		case <-c.done:
			return
		case <-t.C:
		}
		if c.wc.silentFor() > udpDeadAfter && !c.wc.uploading() {
			c.fail(fmt.Errorf("%w: the proxy is silent", errUDPClosed))
			return
		}
		c.mu.Lock()
		idle := len(c.streams) == 0 && c.pending == 0 && (c.draining || time.Since(c.idleSince) > udpIdleClose)
		c.mu.Unlock()
		if idle {
			c.fail(errUDPClosed)
			return
		}
		c.control(func() error { return c.fr.WritePing(false, [8]byte{'k', 'u', 'm', 'o'}) })
	}
}

// writeLoop writes what control and the packets queue, control first, and flushes when nothing more waits.
func (c *udpConn) writeLoop() {
	for {
		var err error
		select {
		case <-c.done:
			return
		case fn := <-c.ctrl:
			_ = c.nc.SetWriteDeadline(time.Now().Add(udpWriteWait))
			err = fn()
		case p := <-c.data:
			_ = c.nc.SetWriteDeadline(time.Now().Add(udpWriteWait))
			err = c.writePacket(p)
		}
	more:
		for err == nil {
			select {
			case fn := <-c.ctrl:
				err = fn()
				continue
			default:
			}
			select {
			case fn := <-c.ctrl:
				err = fn()
			case p := <-c.data:
				err = c.writePacket(p)
			default:
				break more
			}
		}
		if err == nil {
			err = c.bw.Flush()
		}
		if err != nil {
			c.fail(fmt.Errorf("%w: %w", errUDPClosed, err))
			return
		}
	}
}

// writePacket writes a capsule as DATA frames when the windows have room for it; otherwise it is dropped.
func (c *udpConn) writePacket(p udpPacket) error {
	n := int64(len(p.capsule))
	c.mu.Lock()
	id := p.u.id
	if id == 0 || p.u.ended.Load() || p.u.sendWin < n || c.sendWin < n {
		c.mu.Unlock()
		return nil
	}
	p.u.sendWin -= n
	c.sendWin -= n
	limit := c.maxFrame
	c.mu.Unlock()
	for b := p.capsule; len(b) > 0; {
		k := min(len(b), limit)
		if err := c.fr.WriteData(id, false, b[:k]); err != nil {
			return err
		}
		b = b[k:]
	}
	return nil
}

// writeHeaders starts the stream of u with its CONNECT-UDP request (in the writer).
func (c *udpConn) writeHeaders(u *UDPConn, path, token, ua string) error {
	c.mu.Lock()
	c.pending--
	if u.ended.Load() {
		c.mu.Unlock()
		return nil
	}
	id := c.nextID
	c.nextID += 2
	if c.nextID > 1<<30 {
		c.draining = true
	}
	u.id = id
	u.sendWin = c.initWin
	c.streams[id] = u
	c.mu.Unlock()
	c.hbuf.Reset()
	for _, f := range []hpack.HeaderField{
		{Name: ":method", Value: http.MethodConnect},
		{Name: ":protocol", Value: "connect-udp"},
		{Name: ":scheme", Value: "https"},
		{Name: ":authority", Value: u.authority},
		{Name: ":path", Value: path},
		{Name: "capsule-protocol", Value: "?1"},
		{Name: "proxy-authorization", Value: "Bearer " + token, Sensitive: true},
		{Name: "user-agent", Value: ua},
	} {
		if err := c.henc.WriteField(f); err != nil {
			return err
		}
	}
	return c.fr.WriteHeaders(http2.HeadersFrameParam{StreamID: id, BlockFragment: c.hbuf.Bytes(), EndHeaders: true})
}

func (c *udpConn) stream(id uint32) *UDPConn {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.streams[id]
}

func (c *udpConn) readLoop() {
	for {
		frame, err := c.fr.ReadFrame()
		if err != nil {
			var se http2.StreamError
			if errors.As(err, &se) {
				if u := c.stream(se.StreamID); u != nil {
					c.endStream(u, fmt.Errorf("stream error: %v", se.Code), true)
				}
				continue
			}
			c.fail(fmt.Errorf("%w: %w", errUDPClosed, err))
			return
		}
		switch f := frame.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				c.applySettings(f)
				c.control(c.fr.WriteSettingsAck)
			}
		case *http2.MetaHeadersFrame:
			if u := c.stream(f.StreamID); u != nil {
				c.mu.Lock()
				first := !u.gotHead
				if first {
					u.gotHead = true
					u.status, _ = strconv.Atoi(f.PseudoValue("status"))
				}
				c.mu.Unlock()
				if first {
					close(u.head)
				}
				if f.StreamEnded() {
					c.endStream(u, errUDPEnded, false)
				}
			}
		case *http2.DataFrame:
			c.gotData(f)
		case *http2.WindowUpdateFrame:
			c.mu.Lock()
			if f.StreamID == 0 {
				c.sendWin += int64(f.Increment)
			} else if u := c.streams[f.StreamID]; u != nil {
				u.sendWin += int64(f.Increment)
			}
			c.mu.Unlock()
		case *http2.PingFrame:
			if !f.IsAck() {
				data := f.Data
				c.control(func() error { return c.fr.WritePing(true, data) })
			}
		case *http2.RSTStreamFrame:
			if u := c.stream(f.StreamID); u != nil {
				c.endStream(u, fmt.Errorf("the proxy reset the UDP flow: %v", f.ErrCode), false)
			}
		case *http2.GoAwayFrame:
			c.mu.Lock()
			c.draining = true
			var gone []*UDPConn
			for id, u := range c.streams {
				if id > f.LastStreamID {
					gone = append(gone, u)
				}
			}
			c.mu.Unlock()
			for _, u := range gone {
				c.endStream(u, errors.New("the proxy is going away"), false)
			}
		}
	}
}

// gotData gives the packets of a DATA frame to its flow and tops up the windows (a frame of a flow that ended still counts against
// the connection's window).
func (c *udpConn) gotData(f *http2.DataFrame) {
	length := f.Length
	if c.connUnacked += length; c.connUnacked >= udpWindowStep {
		n := c.connUnacked
		c.connUnacked = 0
		c.control(func() error { return c.fr.WriteWindowUpdate(0, n) })
	}
	u := c.stream(f.StreamID)
	if u == nil {
		return
	}
	if u.unacked += length; u.unacked >= udpWindowStep && !f.StreamEnded() {
		n, id := u.unacked, f.StreamID
		u.unacked = 0
		c.control(func() error { return c.fr.WriteWindowUpdate(id, n) })
	}
	u.pend = append(u.pend, f.Data()...)
	for {
		kind, n1 := parseVarint(u.pend)
		if n1 == 0 {
			break
		}
		size, n2 := parseVarint(u.pend[n1:])
		if n2 == 0 {
			break
		}
		if size > maxCapsule {
			c.endStream(u, errors.New("a capsule is too large"), true)
			return
		}
		end := n1 + n2 + int(size)
		if len(u.pend) < end {
			break
		}
		if body := u.pend[n1+n2 : end]; kind == 0 && len(body) > 0 {
			if ctxID, n := parseVarint(body); n > 0 && ctxID == 0 {
				select {
				case u.in <- append([]byte(nil), body[n:]...):
				default: // the program is slow: UDP may lose a packet
				}
			}
		}
		u.pend = u.pend[end:]
	}
	if len(u.pend) == 0 {
		u.pend = nil
	} else if cap(u.pend) > 4*len(u.pend)+4096 {
		u.pend = append([]byte(nil), u.pend...)
	}
	if f.StreamEnded() {
		c.endStream(u, errUDPEnded, false)
	}
}

// endStream ends u with err and forgets it; reset tells the server, unless it ended the stream itself.
func (c *udpConn) endStream(u *UDPConn, err error, reset bool) {
	u.finish(err)
	c.mu.Lock()
	id := u.id
	if id != 0 && c.streams[id] == u {
		delete(c.streams, id)
		if len(c.streams) == 0 {
			c.idleSince = time.Now()
		}
	}
	c.mu.Unlock()
	if reset && id != 0 {
		c.control(func() error { return c.fr.WriteRSTStream(id, http2.ErrCodeCancel) })
	}
}

// open asks the proxy for a flow to host:port and waits for the answer.
func (c *udpConn) open(ctx context.Context, authority, host string, port int, token, ua string) (*UDPConn, error) {
	c.mu.Lock()
	if c.err != nil {
		err := c.err
		c.mu.Unlock()
		return nil, err
	}
	if c.draining || len(c.streams)+c.pending >= c.maxStreams {
		c.mu.Unlock()
		return nil, ErrBusy
	}
	c.pending++
	c.mu.Unlock()
	u := &UDPConn{c: c, authority: authority, head: make(chan struct{}), in: make(chan []byte, udpReadQueue), done: make(chan struct{})}
	path := "/.well-known/masque/udp/" + pathSegment(host) + "/" + pathSegment(strconv.Itoa(port)) + "/"
	if !c.control(func() error { return c.writeHeaders(u, path, token, ua) }) {
		return nil, c.failure()
	}
	limit := time.NewTimer(answerLimit)
	defer limit.Stop()
	select {
	case <-u.head:
	case <-u.done:
	case <-ctx.Done():
		_ = u.Close()
		return nil, ctx.Err()
	case <-limit.C:
		_ = u.Close()
		return nil, ErrNoAnswer
	case <-c.done:
		return nil, c.failure()
	}
	c.mu.Lock()
	got, status := u.gotHead, u.status
	c.mu.Unlock()
	if got && (status < 200 || status > 299) {
		_ = u.Close()
		return nil, &StatusError{Code: status}
	}
	if !got || u.ended.Load() {
		return nil, u.failure()
	}
	return u, nil
}

// UDPConn is the packets of one destination, both ways.
type UDPConn struct {
	c         *udpConn
	authority string

	// Under c.mu.
	id      uint32
	sendWin int64
	gotHead bool
	status  int

	head  chan struct{}
	in    chan []byte
	done  chan struct{}
	ended atomic.Bool
	err   error // set before done is closed
	fin   sync.Once

	// The reader's alone.
	pend    []byte
	unacked uint32
}

func (u *UDPConn) finish(err error) {
	u.fin.Do(func() {
		u.err = err
		u.ended.Store(true)
		close(u.done)
	})
}

func (u *UDPConn) failure() error {
	select {
	case <-u.done:
		return u.err
	default:
		return errUDPEnded
	}
}

// WritePacket sends one packet (or drops it, when the connection cannot take it now).
func (u *UDPConn) WritePacket(p []byte) error {
	select {
	case <-u.done:
		return u.err
	default:
	}
	capsule := appendVarint(make([]byte, 0, len(p)+8), 0) // the type: DATAGRAM
	capsule = appendVarint(capsule, uint64(len(p)+1))
	capsule = append(capsule, 0) // the context: 0
	capsule = append(capsule, p...)
	select {
	case u.c.data <- udpPacket{u: u, capsule: capsule}:
	default: // full: UDP may lose a packet
	}
	return nil
}

// ReadPacket waits for the next packet.
func (u *UDPConn) ReadPacket() ([]byte, error) {
	select {
	case p := <-u.in:
		return p, nil
	case <-u.done:
		select {
		case p := <-u.in:
			return p, nil
		default:
			return nil, u.err
		}
	}
}

func (u *UDPConn) Close() error {
	u.c.endStream(u, net.ErrClosed, true)
	return nil
}

func (u *UDPConn) LocalAddr() net.Addr { return u.c.nc.LocalAddr() }

// pathSegment percent-encodes everything but the unreserved characters of RFC 3986.
func pathSegment(s string) string {
	const hex = "0123456789ABCDEF"
	var b []byte
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case 'a' <= c && c <= 'z', 'A' <= c && c <= 'Z', '0' <= c && c <= '9', c == '-', c == '.', c == '_', c == '~':
			b = append(b, c)
		default:
			b = append(b, '%', hex[c>>4], hex[c&15])
		}
	}
	return string(b)
}

// appendVarint appends v as a variable-length integer of QUIC (RFC 9000, 16).
func appendVarint(b []byte, v uint64) []byte {
	switch {
	case v < 1<<6:
		return append(b, byte(v))
	case v < 1<<14:
		return append(b, 0x40|byte(v>>8), byte(v))
	case v < 1<<30:
		return append(b, 0x80|byte(v>>24), byte(v>>16), byte(v>>8), byte(v))
	default:
		return append(b, 0xc0|byte(v>>56), byte(v>>48), byte(v>>40), byte(v>>32), byte(v>>24), byte(v>>16), byte(v>>8), byte(v))
	}
}

// parseVarint reads one from the start of b: its value and its length (0 when b is too short).
func parseVarint(b []byte) (uint64, int) {
	if len(b) == 0 {
		return 0, 0
	}
	n := 1 << (b[0] >> 6)
	if len(b) < n {
		return 0, 0
	}
	v := uint64(b[0] & 0x3f)
	for i := 1; i < n; i++ {
		v = v<<8 | uint64(b[i])
	}
	return v, n
}
