package ipc

import (
	"bufio"
	"context"
	"log/slog"
	"net"
	"sync"
	"sync/atomic"
	"time"
)

type frame struct {
	kind byte
	data []byte
}

type peer struct {
	ctx         context.Context
	cancel      context.CancelFunc
	conn        net.Conn
	media       bool
	role        string // accessed under Server.mu
	queue       chan frame
	mouseMu     sync.Mutex
	latestMouse []byte
	mouseNotify chan struct{}
	done        chan struct{}
	once        sync.Once
	// lastSeen is the UnixNano of the last successfully read or written frame.
	lastSeen atomic.Int64
}

func (p *peer) touch() { p.lastSeen.Store(time.Now().UnixNano()) }

func (p *peer) close() {
	p.once.Do(func() {
		p.cancel()
		close(p.done)
		_ = p.conn.Close()
	})
}

// Unlike broadcast traffic, a caller is waiting for this response. Allow the
// writer to drain a transient backlog, but never block indefinitely.
func (p *peer) reply(data []byte, timeout time.Duration) bool {
	if p.send(Control, data) {
		return true
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-p.done:
		return false
	case <-timer.C:
		return false
	case p.queue <- frame{Control, data}:
		return true
	}
}

func (p *peer) send(kind byte, data []byte) bool {
	select {
	case <-p.done:
		return false
	case p.queue <- frame{kind, data}:
		return true
	default:
		// Never instantaneously kill the control/host pipe on transient burst overload:
		// truly dead pipes are already reaped by Server.write's 5s write deadline.
		return false
	}
}

// sendReliable queues a frame that must not be lost to a transient full queue
// (file transfer chunks). It waits up to timeout for the writer to drain one
// slot; the writer's own 5s write deadline still reaps dead pipes.
func (p *peer) sendReliable(kind byte, data []byte, timeout time.Duration) bool {
	select {
	case <-p.done:
		return false
	case p.queue <- frame{kind, data}:
		return true
	default:
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-p.done:
		return false
	case <-timer.C:
		return false
	case p.queue <- frame{kind, data}:
		return true
	}
}

func (p *peer) sendCoalesced(data []byte) bool {
	select {
	case <-p.done:
		return false
	default:
	}
	p.mouseMu.Lock()
	p.latestMouse = data
	p.mouseMu.Unlock()
	select {
	case p.mouseNotify <- struct{}{}:
	default:
	}
	return true
}

func (p *peer) takeMouse() []byte {
	p.mouseMu.Lock()
	d := p.latestMouse
	p.latestMouse = nil
	p.mouseMu.Unlock()
	return d
}

func (s *Server) write(p *peer) {
	defer s.wg.Done()
	defer p.close()
	bufSz := controlBufSz
	if p.media {
		bufSz = mediaBufSz
	}
	bw := bufio.NewWriterSize(p.conn, bufSz)
	writeAndFlush := func(firstKind byte, firstData []byte) error {
		if err := p.conn.SetWriteDeadline(time.Now().Add(s.ioTimeout)); err != nil {
			return err
		}
		if err := WriteFrame(bw, firstKind, firstData); err != nil {
			return err
		}
		// Coalesce immediately available queued frames into one buffered flush.
		for i := 0; i < 15; i++ {
			select {
			case f := <-p.queue:
				if err := WriteFrame(bw, f.kind, f.data); err != nil {
					return err
				}
			default:
				if !p.media {
					if m := p.takeMouse(); m != nil {
						if err := WriteFrame(bw, Input, m); err != nil {
							return err
						}
					}
				}
				return bw.Flush()
			}
		}
		return bw.Flush()
	}
	for {
		select {
		case <-p.done:
			return
		case f := <-p.queue:
			if err := writeAndFlush(f.kind, f.data); err != nil {
				slog.Debug("ipc write failed", "media", p.media, "kind", f.kind, "error", err)
				return
			}
			p.touch()
		case <-p.mouseNotify:
			if m := p.takeMouse(); m != nil {
				if err := writeAndFlush(Input, m); err != nil {
					slog.Debug("ipc mouse write failed", "error", err)
					return
				}
			}
		}
	}
}

func (s *Server) writeFrame(conn net.Conn, kind byte, data []byte) error {
	if err := conn.SetWriteDeadline(time.Now().Add(s.ioTimeout)); err != nil {
		return err
	}
	return WriteFrame(conn, kind, data)
}
