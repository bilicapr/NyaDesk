package relay

import (
	"encoding/binary"
	"errors"
	"net"
	"time"

	"github.com/coder/websocket"
)

const (
	batchProtocol = "nyadesk.relay.batch.v1"
	maxBatchCount = 16
	maxBatchBytes = maxBatchCount * (maxRelayPacket + 2)
	batchWindow   = time.Millisecond
)

// Validate the entire frame before exposing any datagram to QUIC.
func splitBatch(data []byte, out *[maxBatchCount][]byte) int {
	n := 0
	for len(data) > 0 {
		if n == maxBatchCount || len(data) < 2 {
			return 0
		}
		size := int(binary.BigEndian.Uint16(data))
		data = data[2:]
		if size == 0 || size > maxRelayPacket || size > len(data) {
			return 0
		}
		out[n] = data[:size:size]
		data = data[size:]
		n++
	}
	return n
}

// WriteTo transfers a copy to a bounded queue; callers can reuse their buffer
// immediately. A changed deadline wakes all writers blocked by backpressure.
func (p *PacketConn) enqueue(buf []byte) error {
	if len(buf) == 0 || len(buf) > maxRelayPacket {
		return errors.New("invalid relay datagram length")
	}
	packet := append([]byte(nil), buf...)
	for {
		p.deadlineMu.Lock()
		dl, wake := p.writeDL, p.writeWake
		p.deadlineMu.Unlock()
		var timeout <-chan time.Time
		var timer *time.Timer
		if !dl.IsZero() {
			if time.Until(dl) <= 0 {
				return timeoutError{}
			}
			timer = time.NewTimer(time.Until(dl))
			timeout = timer.C
		}
		select {
		case <-p.closed:
			if timer != nil {
				timer.Stop()
			}
			return net.ErrClosed
		case p.outgoing <- packet:
			if timer != nil {
				timer.Stop()
			}
			return nil
		case <-timeout:
			return timeoutError{}
		case <-wake:
			if timer != nil {
				timer.Stop()
			}
		}
	}
}

// Only the writer owns the frame. The timer starts with the first packet;
// later arrivals never extend the wait for interactive traffic.
func (p *PacketConn) writeLoop() {
	defer p.Close()
	frame := make([]byte, 0, maxBatchBytes)
	for {
		var packet []byte
		select {
		case <-p.closed:
			return
		case packet = <-p.outgoing:
		}
		frame = frame[:0]
		timer := time.NewTimer(batchWindow)
	collect:
		for n := 1; ; n++ {
			frame = binary.BigEndian.AppendUint16(frame, uint16(len(packet)))
			frame = append(frame, packet...)
			if n == maxBatchCount {
				break
			}
			select {
			case <-p.closed:
				timer.Stop()
				return
			case <-timer.C:
				break collect
			case packet = <-p.outgoing:
			}
		}
		timer.Stop()
		if err := p.conn.Write(p.ctx, websocket.MessageBinary, frame); err != nil {
			p.logger().Warn("relay batch write ended", "error", err)
			return
		}
	}
}
