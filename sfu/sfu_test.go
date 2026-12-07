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

func TestSFUMungedRealWorldSDP(t *testing.T) {
	sfu, err := NewSFUServer(SFUConfig{Port: 0})
	if err != nil {
		t.Fatalf("NewSFUServer: %v", err)
	}
	defer sfu.Close()

	// Real-world Host PC (default codecs + extra Opus/H264 fmtp parameters matching iOS/Web)
	hostME := &webrtc.MediaEngine{}
	if err := hostME.RegisterDefaultCodecs(); err != nil {
		t.Fatalf("hostME: %v", err)
	}
	hostAPI := webrtc.NewAPI(webrtc.WithMediaEngine(hostME))
	hostPC, err := hostAPI.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatalf("hostPC: %v", err)
	}
	defer hostPC.Close()

	hostVideoOut, _ := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000},
		"host-cam", "host-stream",
	)
	hostAudioOut, _ := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
		"host-mic", "host-stream",
	)
	_, _ = hostPC.AddTransceiverFromTrack(hostVideoOut, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})
	_, _ = hostPC.AddTransceiverFromTrack(hostAudioOut, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})
	for i := 1; i < MaxViewerMicSlots; i++ {
		_, _ = hostPC.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
	}

	var hostSlot0Count atomic.Uint64
	hostPC.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		if track.Kind() == webrtc.RTPCodecTypeAudio && track.Codec().MimeType == webrtc.MimeTypeOpus {
			for {
				if _, _, err := track.ReadRTP(); err != nil {
					return
				}
				hostSlot0Count.Add(1)
			}
		}
	})

	hostOffer, _ := hostPC.CreateOffer(nil)
	gH := webrtc.GatheringCompletePromise(hostPC)
	_ = hostPC.SetLocalDescription(hostOffer)
	<-gH

	// Inject real-world iOS SDP munges (Opus maxaveragebitrate/ptime + H264 x-google-start-bitrate)
	mungedHostSDP := strings.Replace(
		hostPC.LocalDescription().SDP,
		"a=fmtp:111 minptime=10;useinbandfec=1",
		"a=fmtp:111 minptime=10;useinbandfec=1;maxaveragebitrate=48000;ptime=20",
		1,
	)
	mungedHostSDP = strings.Replace(
		mungedHostSDP,
		"profile-level-id=42e01f",
		"profile-level-id=42e01f;x-google-start-bitrate=1600;x-google-min-bitrate=900;x-google-max-bitrate=3200",
		1,
	)

	hostAnsSDP, err := sfu.HandleHostOffer(mungedHostSDP)
	if err != nil {
		t.Fatalf("HandleHostOffer(munged): %v", err)
	}
	if !strings.Contains(strings.ToLower(hostAnsSDP), "opus/48000/2") {
		t.Fatalf("expected hostAnsSDP to negotiate opus/48000/2, got:\n%s", hostAnsSDP)
	}
	if strings.Contains(strings.ToLower(hostAnsSDP), "pcmu/8000") || strings.Contains(strings.ToLower(hostAnsSDP), "g722/8000") {
		t.Fatalf("hostAnsSDP must NOT fall back to PCMU/G722:\n%s", hostAnsSDP)
	}
	if !strings.Contains(strings.ToLower(hostAnsSDP), "h264/90000") || strings.Contains(strings.ToLower(hostAnsSDP), "vp8/90000") {
		t.Fatalf("expected hostAnsSDP to select H264 and exclude VP8:\n%s", hostAnsSDP)
	}
	if err := hostPC.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: hostAnsSDP}); err != nil {
		t.Fatalf("host SetRemoteDescription: %v", err)
	}
	waitConnected(t, hostPC, "mungedHostPC")

	// Browser Viewer with default codecs + munged Opus & H264 SDP
	vME := &webrtc.MediaEngine{}
	_ = vME.RegisterDefaultCodecs()
	vAPI := webrtc.NewAPI(webrtc.WithMediaEngine(vME))
	vPC, _ := vAPI.NewPeerConnection(webrtc.Configuration{})
	defer vPC.Close()
	_, _ = vPC.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
	vMic, _ := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
		"v-mic", "v-stream",
	)
	_, _ = vPC.AddTransceiverFromTrack(vMic, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})

	var viewerAudioCount atomic.Uint64
	var viewerVideoCount atomic.Uint64
	vPC.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		for {
			if _, _, err := track.ReadRTP(); err != nil {
				return
			}
			if track.Kind() == webrtc.RTPCodecTypeAudio {
				viewerAudioCount.Add(1)
			} else if track.Kind() == webrtc.RTPCodecTypeVideo {
				viewerVideoCount.Add(1)
			}
		}
	})

	vOffer, _ := vPC.CreateOffer(nil)
	gV := webrtc.GatheringCompletePromise(vPC)
	_ = vPC.SetLocalDescription(vOffer)
	<-gV

	mungedViewerSDP := strings.Replace(
		vPC.LocalDescription().SDP,
		"a=fmtp:111 minptime=10;useinbandfec=1",
		"a=fmtp:111 minptime=10;useinbandfec=1;maxaveragebitrate=48000;ptime=20",
		1,
	)
	vAnsSDP, slot, err := sfu.HandleViewerOffer("v-munged", mungedViewerSDP)
	if err != nil {
		t.Fatalf("HandleViewerOffer(munged): %v", err)
	}
	if slot != 0 {
		t.Fatalf("expected slot 0, got %d", slot)
	}
	if !strings.Contains(strings.ToLower(vAnsSDP), "opus/48000/2") || strings.Contains(strings.ToLower(vAnsSDP), "pcmu/8000") {
		t.Fatalf("expected viewerAnsSDP to negotiate opus/48000/2 without PCMU:\n%s", vAnsSDP)
	}
	if err := vPC.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: vAnsSDP}); err != nil {
		t.Fatalf("viewer SetRemoteDescription: %v", err)
	}
	waitConnected(t, vPC, "mungedViewerPC")

	for i := uint16(0); i < 15; i++ {
		_ = hostVideoOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 106, SequenceNumber: 100 + i, Timestamp: uint32(i) * 3000, SSRC: 0x55667788},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = hostAudioOut.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 200 + i, Timestamp: uint32(i) * 960, SSRC: 0x66778899},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = vMic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 300 + i, Timestamp: uint32(i) * 960, SSRC: 0x778899aa},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if viewerVideoCount.Load() > 0 && viewerAudioCount.Load() > 0 && hostSlot0Count.Load() > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if viewerVideoCount.Load() == 0 || viewerAudioCount.Load() == 0 || hostSlot0Count.Load() == 0 {
		t.Fatalf("expected 2-way Opus audio & H264 video with munged SDP, got vid=%d hostToViewerAud=%d viewerToHostAud=%d",
			viewerVideoCount.Load(), viewerAudioCount.Load(), hostSlot0Count.Load())
	}
}

func TestSFUExtensionStripAndToggleReconnect(t *testing.T) {
	norm := NewRTPNormalizer(960)
	pkt1 := &rtp.Packet{
		Header: rtp.Header{
			Version:        2,
			PayloadType:    111,
			SequenceNumber: 500,
			Timestamp:      9600,
			SSRC:           0x11112222,
		},
		Payload: []byte{0xf8, 0xff, 0xfe},
	}
	_ = pkt1.SetExtension(1, []byte("0"))
	norm.Normalize(pkt1)
	if pkt1.Extension || pkt1.ExtensionProfile != 0 || pkt1.Extensions != nil {
		t.Fatalf("expected Normalize to strip RTP header extensions")
	}
	if pkt1.SequenceNumber != 0 || pkt1.Timestamp != 9600 {
		t.Fatalf("unexpected initial normalized seq/ts: seq=%d ts=%d", pkt1.SequenceNumber, pkt1.Timestamp)
	}

	pkt2 := &rtp.Packet{
		Header: rtp.Header{
			Version:        2,
			PayloadType:    111,
			SequenceNumber: 10,
			Timestamp:      48000,
			SSRC:           0x33334444,
		},
		Payload: []byte{0xf8, 0xff, 0xfe},
	}
	_ = pkt2.SetExtension(3, []byte("1"))
	norm.Normalize(pkt2)
	if pkt2.Extension || pkt2.Extensions != nil {
		t.Fatalf("expected Normalize to strip RTP header extensions on SSRC switch")
	}
	if pkt2.SequenceNumber != 1 || pkt2.Timestamp != 9600+960 {
		t.Fatalf("expected continuous seq=1 ts=10560 on SSRC switch, got seq=%d ts=%d", pkt2.SequenceNumber, pkt2.Timestamp)
	}

	sfu, err := NewSFUServer(SFUConfig{Port: 0})
	if err != nil {
		t.Fatalf("NewSFUServer: %v", err)
	}
	defer sfu.Close()

	connectHost := func() (*webrtc.PeerConnection, *webrtc.TrackLocalStaticRTP, *webrtc.TrackLocalStaticRTP, *atomic.Uint64) {
		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatalf("host pc: %v", err)
		}
		vTrack, _ := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"},
			"host-cam", "stream0",
		)
		aTrack, _ := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
			"host-mic", "stream0",
		)
		_, _ = pc.AddTransceiverFromTrack(vTrack, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})
		_, _ = pc.AddTransceiverFromTrack(aTrack, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})
		for i := 1; i < MaxViewerMicSlots; i++ {
			_, _ = pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		}
		var hostRxAudio atomic.Uint64
		pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
			if track.Kind() == webrtc.RTPCodecTypeAudio {
				for {
					if _, _, err := track.ReadRTP(); err != nil {
						return
					}
					hostRxAudio.Add(1)
				}
			}
		})
		off, _ := pc.CreateOffer(nil)
		g := webrtc.GatheringCompletePromise(pc)
		_ = pc.SetLocalDescription(off)
		<-g
		ansSDP, err := sfu.HandleHostOffer(pc.LocalDescription().SDP)
		if err != nil {
			t.Fatalf("HandleHostOffer: %v", err)
		}
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ansSDP}); err != nil {
			t.Fatalf("host SetRemoteDescription: %v", err)
		}
		waitConnected(t, pc, "host")
		return pc, vTrack, aTrack, &hostRxAudio
	}

	connectViewer := func(id string) (*webrtc.PeerConnection, *webrtc.TrackLocalStaticRTP, *atomic.Uint64, *atomic.Uint64) {
		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatalf("%s pc: %v", id, err)
		}
		_, _ = pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		mic, _ := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
			id+"-mic", id+"-stream",
		)
		_, _ = pc.AddTransceiverFromTrack(mic, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})
		var vidCnt, audCnt atomic.Uint64
		pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
			for {
				if _, _, err := track.ReadRTP(); err != nil {
					return
				}
				if track.Kind() == webrtc.RTPCodecTypeVideo {
					vidCnt.Add(1)
				} else if track.Kind() == webrtc.RTPCodecTypeAudio {
					audCnt.Add(1)
				}
			}
		})
		off, _ := pc.CreateOffer(nil)
		g := webrtc.GatheringCompletePromise(pc)
		_ = pc.SetLocalDescription(off)
		<-g
		ansSDP, _, err := sfu.HandleViewerOffer(id, pc.LocalDescription().SDP)
		if err != nil {
			t.Fatalf("HandleViewerOffer(%s): %v", id, err)
		}
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ansSDP}); err != nil {
			t.Fatalf("%s SetRemoteDescription: %v", id, err)
		}
		waitConnected(t, pc, id)
		return pc, mic, &vidCnt, &audCnt
	}

	host1, h1Vid, h1Aud, _ := connectHost()
	v1PC, _, _, _ := connectViewer("v1")
	v2PC, v2Mic, v2Vid, v2Aud := connectViewer("v2")
	defer v2PC.Close()

	// Close viewer 1 mid-stream and ensure viewer 2 still receives audio + video.
	sfu.CloseViewer("v1")
	_ = v1PC.Close()

	for i := uint16(0); i < 12; i++ {
		_ = h1Vid.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 106, SequenceNumber: 10 + i, Timestamp: uint32(i) * 3000, SSRC: 0x1001},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = h1Aud.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 20 + i, Timestamp: uint32(i) * 960, SSRC: 0x1002},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && (v2Vid.Load() == 0 || v2Aud.Load() == 0) {
		time.Sleep(20 * time.Millisecond)
	}
	if v2Vid.Load() == 0 || v2Aud.Load() == 0 {
		t.Fatalf("v2 failed after v1 closed: vid=%d aud=%d", v2Vid.Load(), v2Aud.Load())
	}

	// Simulate Standby -> resume by closing Host1 and connecting Host2.
	sfu.CloseHost()
	_ = host1.Close()

	host2, h2Vid, h2Aud, host2Rx := connectHost()
	defer host2.Close()

	prevV2Vid := v2Vid.Load()
	prevV2Aud := v2Aud.Load()
	for i := uint16(0); i < 12; i++ {
		_ = h2Vid.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 106, SequenceNumber: 100 + i, Timestamp: uint32(i) * 3000, SSRC: 0x2001},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = h2Aud.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 200 + i, Timestamp: uint32(i) * 960, SSRC: 0x2002},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v2Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 300 + i, Timestamp: uint32(i) * 960, SSRC: 0x2003},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}

	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if v2Vid.Load() > prevV2Vid && v2Aud.Load() > prevV2Aud && host2Rx.Load() > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if v2Vid.Load() <= prevV2Vid || v2Aud.Load() <= prevV2Aud || host2Rx.Load() == 0 {
		t.Fatalf("expected resumed host->viewer audio/video and viewer->host audio, got v2Vid=%d->%d v2Aud=%d->%d host2Rx=%d",
			prevV2Vid, v2Vid.Load(), prevV2Aud, v2Aud.Load(), host2Rx.Load())
	}
}

func TestSFUHostPlaybackOnlyToDuplexSwitch(t *testing.T) {
	sfu, err := NewSFUServer(SFUConfig{Port: 0})
	if err != nil {
		t.Fatalf("NewSFUServer: %v", err)
	}
	defer sfu.Close()

	connectViewer := func(id string) (*webrtc.PeerConnection, *webrtc.TrackLocalStaticRTP, *atomic.Uint64, *atomic.Uint64) {
		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatalf("%s pc: %v", id, err)
		}
		_, _ = pc.AddTransceiverFromKind(webrtc.RTPCodecTypeVideo, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		mic, _ := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
			id+"-mic", id+"-stream",
		)
		_, _ = pc.AddTransceiverFromTrack(mic, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})
		var vidCnt, audCnt atomic.Uint64
		pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
			for {
				if _, _, err := track.ReadRTP(); err != nil {
					return
				}
				if track.Kind() == webrtc.RTPCodecTypeVideo {
					vidCnt.Add(1)
				} else if track.Kind() == webrtc.RTPCodecTypeAudio {
					audCnt.Add(1)
				}
			}
		})
		off, _ := pc.CreateOffer(nil)
		g := webrtc.GatheringCompletePromise(pc)
		_ = pc.SetLocalDescription(off)
		<-g
		ansSDP, _, err := sfu.HandleViewerOffer(id, pc.LocalDescription().SDP)
		if err != nil {
			t.Fatalf("HandleViewerOffer(%s): %v", id, err)
		}
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ansSDP}); err != nil {
			t.Fatalf("%s SetRemoteDescription: %v", id, err)
		}
		waitConnected(t, pc, id)
		return pc, mic, &vidCnt, &audCnt
	}

	connectHost := func(withMic bool) (*webrtc.PeerConnection, *webrtc.TrackLocalStaticRTP, *webrtc.TrackLocalStaticRTP, map[string]*atomic.Uint64, *sync.Mutex) {
		pc, err := webrtc.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatalf("host pc: %v", err)
		}
		vTrack, _ := webrtc.NewTrackLocalStaticRTP(
			webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000, SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"},
			"host-cam", "stream0",
		)
		_, _ = pc.AddTransceiverFromTrack(vTrack, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly})

		var aTrack *webrtc.TrackLocalStaticRTP
		if withMic {
			aTrack, _ = webrtc.NewTrackLocalStaticRTP(
				webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
				"host-mic", "stream0",
			)
			_, _ = pc.AddTransceiverFromTrack(aTrack, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendrecv})
		} else {
			_, _ = pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		}
		for i := 1; i < MaxViewerMicSlots; i++ {
			_, _ = pc.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly})
		}

		var mu sync.Mutex
		slotCounts := make(map[string]*atomic.Uint64)
		pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
			if track.Kind() == webrtc.RTPCodecTypeAudio {
				c := &atomic.Uint64{}
				mu.Lock()
				slotCounts[track.ID()] = c
				mu.Unlock()
				for {
					if _, _, err := track.ReadRTP(); err != nil {
						return
					}
					c.Add(1)
				}
			}
		})
		off, _ := pc.CreateOffer(nil)
		g := webrtc.GatheringCompletePromise(pc)
		_ = pc.SetLocalDescription(off)
		<-g
		ansSDP, err := sfu.HandleHostOffer(pc.LocalDescription().SDP)
		if err != nil {
			t.Fatalf("HandleHostOffer(withMic=%v): %v", withMic, err)
		}
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: ansSDP}); err != nil {
			t.Fatalf("host SetRemoteDescription: %v", err)
		}
		waitConnected(t, pc, fmt.Sprintf("host(withMic=%v)", withMic))
		return pc, vTrack, aTrack, slotCounts, &mu
	}

	v1PC, v1Mic, v1Vid, v1Aud := connectViewer("vp1")
	defer v1PC.Close()
	v2PC, v2Mic, v2Vid, v2Aud := connectViewer("vp2")
	defer v2PC.Close()

	// Phase 1: Host in playbackOnly mode (Mic=OFF, Loa=ON) receives both viewers
	h1, h1Vid, _, h1Slots, h1Mu := connectHost(false)
	for i := uint16(0); i < 10; i++ {
		_ = h1Vid.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 106, SequenceNumber: 10 + i, Timestamp: uint32(i) * 3000, SSRC: 0x3001},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = v1Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 100 + i, Timestamp: uint32(i) * 960, SSRC: 0x3010},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v2Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 200 + i, Timestamp: uint32(i) * 960, SSRC: 0x3020},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		h1Mu.Lock()
		c0 := h1Slots["viewer-mic-0"]
		c1 := h1Slots["viewer-mic-1"]
		h1Mu.Unlock()
		if v1Vid.Load() > 0 && c0 != nil && c0.Load() > 0 && c1 != nil && c1.Load() > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	h1Mu.Lock()
	if h1Slots["viewer-mic-0"] == nil || h1Slots["viewer-mic-0"].Load() == 0 || h1Slots["viewer-mic-1"] == nil || h1Slots["viewer-mic-1"].Load() == 0 {
		h1Mu.Unlock()
		t.Fatalf("playbackOnly host failed to receive both viewer mics")
	}
	h1Mu.Unlock()

	// Phase 2: Switch Host to duplex (Mic=ON, Loa=ON) -> 2-way works for both viewers
	sfu.CloseHost()
	_ = h1.Close()

	h2, h2Vid, h2Aud, h2Slots, h2Mu := connectHost(true)
	prevV1Vid, prevV2Vid := v1Vid.Load(), v2Vid.Load()
	for i := uint16(0); i < 12; i++ {
		_ = h2Vid.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 106, SequenceNumber: 300 + i, Timestamp: uint32(i) * 3000, SSRC: 0x4001},
			Payload: []byte{0x65, 0x88, 0x84, 0x21},
		})
		_ = h2Aud.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 400 + i, Timestamp: uint32(i) * 960, SSRC: 0x4002},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v1Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 500 + i, Timestamp: uint32(i) * 960, SSRC: 0x3010},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v2Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 600 + i, Timestamp: uint32(i) * 960, SSRC: 0x3020},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}
	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		h2Mu.Lock()
		c0 := h2Slots["viewer-mic-0"]
		c1 := h2Slots["viewer-mic-1"]
		h2Mu.Unlock()
		if v1Vid.Load() > prevV1Vid && v2Vid.Load() > prevV2Vid && v1Aud.Load() > 0 && v2Aud.Load() > 0 && c0 != nil && c0.Load() > 0 && c1 != nil && c1.Load() > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	h2Mu.Lock()
	c0, c1 := h2Slots["viewer-mic-0"], h2Slots["viewer-mic-1"]
	h2Mu.Unlock()
	if v1Aud.Load() == 0 || v2Aud.Load() == 0 || c0 == nil || c0.Load() == 0 || c1 == nil || c1.Load() == 0 {
		t.Fatalf("duplex switch failed: v1Aud=%d v2Aud=%d c0=%v c1=%v", v1Aud.Load(), v2Aud.Load(), c0, c1)
	}

	// Phase 3: Switch Host back to playbackOnly (Mic=OFF, Loa=ON) -> viewer mics keep working
	sfu.CloseHost()
	_ = h2.Close()

	h3, _, _, h3Slots, h3Mu := connectHost(false)
	defer h3.Close()
	for i := uint16(0); i < 10; i++ {
		_ = v1Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 700 + i, Timestamp: uint32(i) * 960, SSRC: 0x3010},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		_ = v2Mic.WriteRTP(&rtp.Packet{
			Header: rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: 800 + i, Timestamp: uint32(i) * 960, SSRC: 0x3020},
			Payload: []byte{0xf8, 0xff, 0xfe},
		})
		time.Sleep(15 * time.Millisecond)
	}
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		h3Mu.Lock()
		c0 = h3Slots["viewer-mic-0"]
		c1 = h3Slots["viewer-mic-1"]
		h3Mu.Unlock()
		if c0 != nil && c0.Load() > 0 && c1 != nil && c1.Load() > 0 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	h3Mu.Lock()
	if h3Slots["viewer-mic-0"] == nil || h3Slots["viewer-mic-0"].Load() == 0 || h3Slots["viewer-mic-1"] == nil || h3Slots["viewer-mic-1"].Load() == 0 {
		h3Mu.Unlock()
		t.Fatalf("switch back to playbackOnly failed to receive both viewer mics")
	}
	h3Mu.Unlock()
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
