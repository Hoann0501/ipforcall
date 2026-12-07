package main

import (
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestSFUFanoutAndMultiViewerMic(t *testing.T) {
	sfu, err := NewSFUServer(SFUConfig{Port: 0})
	if err != nil {
		t.Fatalf("NewSFUServer: %v", err)
	}
	defer sfu.Close()

	// 1. Connect Host peer (1 video sendonly + 1 audio sendrecv + 3 audio recvonly)
	hostPC, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatalf("host NewPeerConnection: %v", err)
	}
	defer hostPC.Close()

	hostVideoOut, err := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"},
		"host-cam", "host-stream",
	)
	if err != nil {
		t.Fatalf("hostVideoOut: %v", err)
	}
	if _, err := hostPC.AddTransceiverFromTrack(hostVideoOut, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly}); err != nil {
		t.Fatalf("host add video: %v", err)
	}

	hostAudioOut, err := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
		"host-mic", "host-stream",
	)
	if err != nil {
		t.Fatalf("hostAudioOut: %v", err)
	}
	if _, err := hostPC.AddTransceiverFromTrack(hostAudioOut, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv}); err != nil {
		t.Fatalf("host add audio slot 0: %v", err)
	}
	for i := 1; i < MaxViewerMicSlots; i++ {
		if _, err := hostPC.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
			t.Fatalf("host add audio recv slot %d: %v", i, err)
		}
	}

	var hostSlotMutex sync.Mutex
	hostSlotPackets := make(map[string]*atomic.Uint64)
	hostPC.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		counter := &atomic.Uint64{}
		hostSlotMutex.Lock()
		hostSlotPackets[track.ID()] = counter
		hostSlotMutex.Unlock()
		for {
			if _, _, err := track.ReadRTP(); err != nil {
				return
			}
			counter.Add(1)
		}
	})

	hostOffer, err := hostPC.CreateOffer(nil)
	if err != nil {
		t.Fatalf("host CreateOffer: %v", err)
	}
	gatherHost := webrtc.GatheringCompletePromise(hostPC)
	if err := hostPC.SetLocalDescription(hostOffer); err != nil {
		t.Fatalf("host SetLocalDescription: %v", err)
	}
	<-gatherHost

	hostAnswerSDP, err := sfu.HandleHostOffer(hostPC.LocalDescription().SDP)
	if err != nil {
		t.Fatalf("sfu HandleHostOffer: %v", err)
	}
	if mCount := strings.Count(hostAnswerSDP, "\nm="); mCount != 5 {
		t.Fatalf("expected 5 media sections in host answer SDP, got %d:\n%s", mCount, hostAnswerSDP)
	}
	if err := hostPC.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: hostAnswerSDP}); err != nil {
		t.Fatalf("host SetRemoteDescription: %v", err)
	}

	// Wait for Host ICE connected
	waitConnected(t, hostPC, "hostPC")

	// 2. Connect 2 Viewers (both recvonly video + sendrecv mic audio)
	type clientViewer struct {
		id      string
		pc      *webrtc.PeerConnection
		micOut  *webrtc.TrackLocalStaticRTP
		vidCnt  atomic.Uint64
		audCnt  atomic.Uint64
		micSlot int
	}

	makeViewer := func(id string) *clientViewer {
		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatalf("%s pc: %v", id, err)
		}
		if _, err := pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
			t.Fatalf("%s add video recv: %v", id, err)
		}
		micOut, err := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
			id+"-mic", id+"-stream",
		)
		if err != nil {
			t.Fatalf("%s mic track: %v", id, err)
		}
		if _, err := pc.AddTransceiverFromTrack(micOut, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv}); err != nil {
			t.Fatalf("%s add audio sendrecv: %v", id, err)
		}
		cv := &clientViewer{id: id, pc: pc, micOut: micOut}
		pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
			for {
				if _, _, err := track.ReadRTP(); err != nil {
					return
				}
				if track.Kind() == webrtc.RTPCodecTypeVideo {
					cv.vidCnt.Add(1)
				} else {
					cv.audCnt.Add(1)
				}
			}
		})

		offer, err := pc.CreateOffer(nil)
		if err != nil {
			t.Fatalf("%s CreateOffer: %v", id, err)
		}
		g := webrtc.GatheringCompletePromise(pc)
		if err := pc.SetLocalDescription(offer); err != nil {
			t.Fatalf("%s SetLocalDescription: %v", id, err)
		}
		<-g

		ans, slot, err := sfu.HandleViewerOffer(id, pc.LocalDescription().SDP)
		if err != nil {
			t.Fatalf("%s HandleViewerOffer: %v", id, err)
		}
		cv.micSlot = slot
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ans}); err != nil {
			t.Fatalf("%s SetRemoteDescription: %v", id, err)
		}
		waitConnected(t, pc, id)
		return cv
	}

	v1 := makeViewer("v1")
	defer v1.pc.Close()
	v2 := makeViewer("v2")
	defer v2.pc.Close()

	if v1.micSlot != 0 || v2.micSlot != 1 {
		t.Fatalf("expected v1=slot 0, v2=slot 1; got v1=%d, v2=%d", v1.micSlot, v2.micSlot)
	}

	// 3. Pump RTP packets Host -> Viewers and Viewers -> Host
	for i := uint16(0); i < 15; i++ {
		_ = hostVideoOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 96, SequenceNumber: 100 + i, Timestamp: uint32(i) * 3000, SSRC: 0x11223344},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = hostAudioOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 200 + i, Timestamp: uint32(i) * 960, SSRC: 0x22334455},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v1.micOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 300 + i, Timestamp: uint32(i) * 960, SSRC: 0x33445566},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v2.micOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 400 + i, Timestamp: uint32(i) * 960, SSRC: 0x44556677},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if v1.vidCnt.Load() > 0 && v2.vidCnt.Load() > 0 && v1.audCnt.Load() > 0 && v2.audCnt.Load() > 0 {
			hostSlotMutex.Lock()
			c0 := hostSlotPackets["viewer-mic-0"]
			c1 := hostSlotPackets["viewer-mic-1"]
			hostSlotMutex.Unlock()
			if c0 != nil && c0.Load() > 0 && c1 != nil && c1.Load() > 0 {
				break
			}
		}
		time.Sleep(30 * time.Millisecond)
	}

	if v1.vidCnt.Load() == 0 || v2.vidCnt.Load() == 0 {
		t.Fatalf("expected both viewers to receive video, got v1=%d v2=%d", v1.vidCnt.Load(), v2.vidCnt.Load())
	}
	if v1.audCnt.Load() == 0 || v2.audCnt.Load() == 0 {
		t.Fatalf("expected both viewers to receive audio, got v1=%d v2=%d", v1.audCnt.Load(), v2.audCnt.Load())
	}
	hostSlotMutex.Lock()
	c0 := hostSlotPackets["viewer-mic-0"]
	c1 := hostSlotPackets["viewer-mic-1"]
	hostSlotMutex.Unlock()
	if c0 == nil || c0.Load() == 0 || c1 == nil || c1.Load() == 0 {
		t.Fatalf("expected host to receive both viewer mic slots concurrently, got slot0=%v slot1=%v", c0, c1)
	}

	// 4. Close v1 -> slot 0 released -> v3 inherits slot 0 cleanly!
	sfu.CloseViewer("v1")
	_ = v1.pc.Close()

	v3 := makeViewer("v3")
	defer v3.pc.Close()
	if v3.micSlot != 0 {
		t.Fatalf("expected v3 to reuse released slot 0, got %d", v3.micSlot)
	}

	// 5. Listen-only viewer (recvonly audio) must NOT allocate a mic slot
	loPC, err := webrtc.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatalf("loPC: %v", err)
	}
	defer loPC.Close()
	if _, err := loPC.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
		t.Fatalf("loPC add video: %v", err)
	}
	if _, err := loPC.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly}); err != nil {
		t.Fatalf("loPC add audio recvonly: %v", err)
	}
	loOffer, err := loPC.CreateOffer(nil)
	if err != nil {
		t.Fatalf("loPC CreateOffer: %v", err)
	}
	loGather := webrtc.GatheringCompletePromise(loPC)
	_ = loPC.SetLocalDescription(loOffer)
	<-loGather
	_, loSlot, err := sfu.HandleViewerOffer("v-listen", loPC.LocalDescription().SDP)
	if err != nil {
		t.Fatalf("loPC HandleViewerOffer: %v", err)
	}
	if loSlot != -1 {
		t.Fatalf("expected listen-only viewer micSlot=-1, got %d", loSlot)
	}
	fmt.Printf("SFU test OK: v1_vid=%d v2_vid=%d slot0=%d slot1=%d\n", v1.vidCnt.Load(), v2.vidCnt.Load(), c0.Load(), c1.Load())
}

func waitConnected(t *testing.T, pc *webrtc.PeerConnection, label string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if pc.ConnectionState() == webrtc.PeerConnectionStateConnected {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("%s did not reach Connected state (state=%s)", label, pc.ConnectionState().String())
}
