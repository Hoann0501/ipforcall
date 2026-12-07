package main

import (
	"sync"

	"github.com/pion/rtp"
)

// RTPNormalizer keeps outgoing RTP sequence numbers monotonic and timestamps
// continuous across upstream source switches (e.g., Standby reconnect or mic slot handoff).
type RTPNormalizer struct {
	mu           sync.Mutex
	initialized  bool
	lastSSRC     uint32
	seqOffset    int32
	tsOffset     int64
	lastOutSeq   uint16
	lastOutTS    uint32
	defaultTSStep uint32
}

func NewRTPNormalizer(defaultTSStep uint32) *RTPNormalizer {
	return &RTPNormalizer{
		defaultTSStep: defaultTSStep,
	}
}

func (n *RTPNormalizer) Reset() {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.initialized = false
	n.lastSSRC = 0
}

func (n *RTPNormalizer) Normalize(pkt *rtp.Packet) {
	if pkt == nil {
		return
	}

	n.mu.Lock()
	defer n.mu.Unlock()

	if !n.initialized {
		n.initialized = true
		n.lastSSRC = pkt.SSRC
		n.seqOffset = -int32(pkt.SequenceNumber)
		n.tsOffset = 0
	} else if pkt.SSRC != n.lastSSRC {
		n.lastSSRC = pkt.SSRC
		n.seqOffset = int32(uint16(n.lastOutSeq+1)) - int32(pkt.SequenceNumber)
		nextTS := uint64(n.lastOutTS) + uint64(n.defaultTSStep)
		n.tsOffset = int64(nextTS) - int64(pkt.Timestamp)
	}

	outSeq := uint16(int32(pkt.SequenceNumber) + n.seqOffset)
	outTS := uint32(int64(pkt.Timestamp) + n.tsOffset)

	pkt.SequenceNumber = outSeq
	pkt.Timestamp = outTS
	// Strip incoming peer-specific RTP header extensions (e.g. sdes:mid)
	// before forwarding so Pion re-adds only extensions negotiated for each target.
	pkt.Extension = false
	pkt.ExtensionProfile = 0
	pkt.Extensions = nil
	n.lastOutSeq = outSeq
	n.lastOutTS = outTS
}
