package session

import (
	"crypto/rand"
	"encoding/binary"
	"strconv"
)

type State string

const (
	Connecting  State = "connecting"
	Authorizing State = "authorizing"
	Connected   State = "connected"
	Closed      State = "closed"
	Failed      State = "failed"
)

func transition(from, to State) bool {
	switch from {
	case "":
		return to == Connecting
	case Connecting:
		return to == Authorizing || to == Closed || to == Failed
	case Authorizing:
		return to == Connected || to == Closed || to == Failed
	case Connected:
		return to == Closed || to == Failed
	default:
		return false
	}
}

func newID() (uint64, string) {
	var b [8]byte
	for {
		rand.Read(b[:])
		if id := binary.LittleEndian.Uint64(b[:]); id != 0 {
			return id, strconv.FormatUint(id, 10)
		}
	}
}

func parseID(s string) (uint64, bool) {
	id, err := strconv.ParseUint(s, 10, 64)
	return id, err == nil && id != 0 && strconv.FormatUint(id, 10) == s
}
