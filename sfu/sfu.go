package main

import (
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
)

const MaxViewerMicSlots = 4

type SFUConfig struct {
	PublicIP    string
	Port        int
	ICEServers  []webrtc.ICEServer
}

type SFUStats struct {
	HostConnected  bool                        `json:"hostConnected"`
	ViewersCount   int                         `json:"viewersCount"`
	ActiveMicSlots int                         `json:"activeMicSlots"`
	VideoPackets   uint64                      `json:"videoPackets"`
	AudioPackets   uint64                      `json:"audioPackets"`
	SlotPackets    [MaxViewerMicSlots]uint64   `json:"slotPackets"`
	ListenPort     int                         `json:"listenPort"`
}

type viewerPeer struct {
	id      string
	pc      *webrtc.PeerConnection
	micSlot int
}

type SFUServer struct {
	cfg        SFUConfig
	api        *webrtc.API
	udpConn    *net.UDPConn
	tcpLn      net.Listener
	listenPort int

	hostVideoTrack   *webrtc.TrackLocalStaticRTP
	hostAudioTrack   *webrtc.TrackLocalStaticRTP
	viewerAudioSlots [MaxViewerMicSlots]*webrtc.TrackLocalStaticRTP

	videoNorm *RTPNormalizer
	audioNorm *RTPNormalizer
	slotNorms [MaxViewerMicSlots]*RTPNormalizer

	hostMu        sync.Mutex
	hostPC        *webrtc.PeerConnection
	hostVideoSSRC uint32

	viewersMu  sync.Mutex
	viewers    map[string]*viewerPeer
	slotOwners [MaxViewerMicSlots]string

	pliMu   sync.Mutex
	lastPLI time.Time

	videoPackets atomic.Uint64
	audioPackets atomic.Uint64
	slotPackets  [MaxViewerMicSlots]atomic.Uint64
}

func registerSFUCodecs(me *webrtc.MediaEngine) error {
	// Register ONLY Opus 48kHz so browsers/iOS munging a=fmtp (maxaveragebitrate/ptime)
	// never fall back to PCMU 8000 Hz or G722.
	if err := me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:  webrtc.MimeTypeOpus,
			ClockRate: 48000,
			Channels:  2,
			RTCPFeedback: []webrtc.RTCPFeedback{
				{Type: webrtc.TypeRTCPFBTransportCC},
			},
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio); err != nil {
		return err
	}

	videoFeedback := []webrtc.RTCPFeedback{
		{Type: "goog-remb"},
		{Type: "ccm", Parameter: "fir"},
		{Type: "nack"},
		{Type: "nack", Parameter: "pli"},
		{Type: webrtc.TypeRTCPFBTransportCC},
	}

	// Register ONLY H264 Constrained Baseline profiles + RTX so iOS hardware H264 is always selected.
	for _, item := range []struct {
		fmtp string
		pt   webrtc.PayloadType
		rtx  webrtc.PayloadType
	}{
		{"level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f", 106, 107},
		{"level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f", 102, 103},
		{"level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42e01f", 108, 109},
		{"level-asymmetry-allowed=1;packetization-mode=0;profile-level-id=42001f", 104, 105},
	} {
		if err := me.RegisterCodec(webrtc.RTPCodecParameters{
			RTPCodecCapability: webrtc.RTPCodecCapability{
				MimeType:     webrtc.MimeTypeH264,
				ClockRate:    90000,
				SDPFmtpLine:  item.fmtp,
				RTCPFeedback: videoFeedback,
			},
			PayloadType: item.pt,
		}, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
		if err := me.RegisterCodec(webrtc.RTPCodecParameters{
			RTPCodecCapability: webrtc.RTPCodecCapability{
				MimeType:  webrtc.MimeTypeRTX,
				ClockRate: 90000,
				SDPFmtpLine: fmt.Sprintf("apt=%d", item.pt),
			},
			PayloadType: item.rtx,
		}, webrtc.RTPCodecTypeVideo); err != nil {
			return err
		}
	}
	return nil
}

func NewSFUServer(cfg SFUConfig) (*SFUServer, error) {
	me := &webrtc.MediaEngine{}
	if err := registerSFUCodecs(me); err != nil {
		return nil, fmt.Errorf("register codecs: %w", err)
	}

	ir := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(me, ir); err != nil {
		return nil, fmt.Errorf("register interceptors: %w", err)
	}

	udpAddr := &net.UDPAddr{IP: net.IPv4zero, Port: cfg.Port}
	udpConn, err := net.ListenUDP("udp4", udpAddr)
	if err != nil {
		return nil, fmt.Errorf("listen udp4 :%d: %w", cfg.Port, err)
	}
	actualPort := udpConn.LocalAddr().(*net.UDPAddr).Port

	tcpAddr := &net.TCPAddr{IP: net.IPv4zero, Port: actualPort}
	tcpLn, err := net.ListenTCP("tcp4", tcpAddr)
	if err != nil && cfg.Port == 0 {
		tcpLn, err = net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4zero, Port: 0})
	}
	if err != nil {
		_ = udpConn.Close()
		return nil, fmt.Errorf("listen tcp4 :%d: %w", actualPort, err)
	}

	se := webrtc.SettingEngine{}
	se.SetICETimeouts(5*time.Second, 15*time.Second, 2*time.Second)
	if pub := strings.TrimSpace(cfg.PublicIP); pub != "" {
		se.SetNAT1To1IPs([]string{pub}, webrtc.ICECandidateTypeHost)
	}
	se.SetICEUDPMux(webrtc.NewICEUDPMux(nil, udpConn))
	se.SetICETCPMux(webrtc.NewICETCPMux(nil, tcpLn, 1024*1024))

	api := webrtc.NewAPI(
		webrtc.WithMediaEngine(me),
		webrtc.WithInterceptorRegistry(ir),
		webrtc.WithSettingEngine(se),
	)

	h264Cap := webrtc.RTPCodecCapability{
		MimeType:  webrtc.MimeTypeH264,
		ClockRate: 90000,
	}
	opusCap := webrtc.RTPCodecCapability{
		MimeType:  webrtc.MimeTypeOpus,
		ClockRate: 48000,
		Channels:  2,
	}

	hostVideoTrack, err := webrtc.NewTrackLocalStaticRTP(h264Cap, "ipfc-video", "ipfc-host")
	if err != nil {
		_ = udpConn.Close()
		_ = tcpLn.Close()
		return nil, err
	}
	hostAudioTrack, err := webrtc.NewTrackLocalStaticRTP(opusCap, "ipfc-audio", "ipfc-host")
	if err != nil {
		_ = udpConn.Close()
		_ = tcpLn.Close()
		return nil, err
	}

	s := &SFUServer{
		cfg:            cfg,
		api:            api,
		udpConn:        udpConn,
		tcpLn:          tcpLn,
		listenPort:     actualPort,
		hostVideoTrack: hostVideoTrack,
		hostAudioTrack: hostAudioTrack,
		videoNorm:      NewRTPNormalizer(3000),
		audioNorm:      NewRTPNormalizer(960),
		viewers:        make(map[string]*viewerPeer),
	}

	for i := 0; i < MaxViewerMicSlots; i++ {
		tr, err := webrtc.NewTrackLocalStaticRTP(
			opusCap,
			fmt.Sprintf("viewer-mic-%d", i),
			"ipfc-viewers",
		)
		if err != nil {
			_ = s.Close()
			return nil, err
		}
		s.viewerAudioSlots[i] = tr
		s.slotNorms[i] = NewRTPNormalizer(960)
	}

	return s, nil
}

func (s *SFUServer) Close() error {
	s.CloseHost()

	s.viewersMu.Lock()
	vList := make([]*viewerPeer, 0, len(s.viewers))
	for id, vp := range s.viewers {
		vList = append(vList, vp)
		delete(s.viewers, id)
	}
	for i := range s.slotOwners {
		s.slotOwners[i] = ""
	}
	s.viewersMu.Unlock()

	for _, vp := range vList {
		if vp.pc != nil {
			_ = vp.pc.Close()
		}
	}

	if s.tcpLn != nil {
		_ = s.tcpLn.Close()
	}
	if s.udpConn != nil {
		_ = s.udpConn.Close()
	}
	return nil
}

func (s *SFUServer) Stats() SFUStats {
	s.hostMu.Lock()
	hostConnected := s.hostPC != nil && s.hostPC.ConnectionState() == webrtc.PeerConnectionStateConnected
	s.hostMu.Unlock()

	s.viewersMu.Lock()
	viewersCount := len(s.viewers)
	activeMicSlots := 0
	for _, owner := range s.slotOwners {
		if owner != "" {
			activeMicSlots++
		}
	}
	s.viewersMu.Unlock()

	var sp [MaxViewerMicSlots]uint64
	for i := 0; i < MaxViewerMicSlots; i++ {
		sp[i] = s.slotPackets[i].Load()
	}

	return SFUStats{
		HostConnected:  hostConnected,
		ViewersCount:   viewersCount,
		ActiveMicSlots: activeMicSlots,
		VideoPackets:   s.videoPackets.Load(),
		AudioPackets:   s.audioPackets.Load(),
		SlotPackets:    sp,
		ListenPort:     s.listenPort,
	}
}

func (s *SFUServer) newPeerConnection() (*webrtc.PeerConnection, error) {
	cfg := webrtc.Configuration{
		ICEServers: s.cfg.ICEServers,
	}
	return s.api.NewPeerConnection(cfg)
}

func (s *SFUServer) HandleHostOffer(offerSDP string) (string, error) {
	if strings.TrimSpace(offerSDP) == "" {
		return "", errors.New("empty host offer sdp")
	}

	pc, err := s.newPeerConnection()
	if err != nil {
		return "", err
	}

	// Pre-attach the 4 fixed Viewer Mic audio tracks so they pair in-order
	// with the Host's 4 audio transceivers (slot 0 sendrecv + slots 1..3 recvonly).
	for i := 0; i < MaxViewerMicSlots; i++ {
		sender, err := pc.AddTrack(s.viewerAudioSlots[i])
		if err != nil {
			_ = pc.Close()
			return "", fmt.Errorf("add viewer slot %d: %w", i, err)
		}
		go drainRTCP(sender)
	}

	pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		log.Printf("[IPForCall-SFU] Host %s track started: codec=%s rate=%d ssrc=%d", track.Kind(), track.Codec().MimeType, track.Codec().ClockRate, track.SSRC())
		switch track.Kind() {
		case webrtc.RTPCodecTypeVideo:
			ssrc := uint32(track.SSRC())
			s.hostMu.Lock()
			if s.hostPC == pc {
				s.hostVideoSSRC = ssrc
			}
			s.hostMu.Unlock()

			// Request initial keyframes so all waiting viewers render immediately.
			go func() {
				s.requestHostKeyframe()
				time.Sleep(600 * time.Millisecond)
				s.requestHostKeyframe()
			}()

			for {
				rtpPkt, _, readErr := track.ReadRTP()
				if readErr != nil {
					return
				}
				s.videoNorm.Normalize(rtpPkt)
				s.videoPackets.Add(1)
				if writeErr := s.hostVideoTrack.WriteRTP(rtpPkt); writeErr != nil && !errors.Is(writeErr, io.ErrClosedPipe) {
					return
				}
			}
		case webrtc.RTPCodecTypeAudio:
			for {
				rtpPkt, _, readErr := track.ReadRTP()
				if readErr != nil {
					return
				}
				s.audioNorm.Normalize(rtpPkt)
				s.audioPackets.Add(1)
				if writeErr := s.hostAudioTrack.WriteRTP(rtpPkt); writeErr != nil && !errors.Is(writeErr, io.ErrClosedPipe) {
					return
				}
			}
		}
	})

	// Swap in the new hostPC before SetRemoteDescription so OnTrack/ICE callbacks see it.
	s.hostMu.Lock()
	oldPC := s.hostPC
	s.hostPC = pc
	s.hostVideoSSRC = 0
	s.hostMu.Unlock()
	if oldPC != nil {
		_ = oldPC.Close()
	}

	pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
		if state == webrtc.ICEConnectionStateFailed || state == webrtc.ICEConnectionStateClosed {
			s.hostMu.Lock()
			if s.hostPC == pc {
				s.hostPC = nil
				s.hostVideoSSRC = 0
			}
			s.hostMu.Unlock()
			_ = pc.Close()
		} else if state == webrtc.ICEConnectionStateConnected {
			go s.requestHostKeyframe()
		}
	})

	offer := webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  offerSDP,
	}
	if err := pc.SetRemoteDescription(offer); err != nil {
		s.CloseHostIf(pc)
		return "", fmt.Errorf("host setRemoteDescription: %w", err)
	}

	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		s.CloseHostIf(pc)
		return "", fmt.Errorf("host createAnswer: %w", err)
	}

	gatherDone := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(answer); err != nil {
		s.CloseHostIf(pc)
		return "", fmt.Errorf("host setLocalDescription: %w", err)
	}

	select {
	case <-gatherDone:
	case <-time.After(2 * time.Second):
	}

	local := pc.LocalDescription()
	if local == nil {
		return answer.SDP, nil
	}
	return local.SDP, nil
}

func (s *SFUServer) CloseHostIf(target *webrtc.PeerConnection) {
	s.hostMu.Lock()
	var toClose *webrtc.PeerConnection
	if target == nil || s.hostPC == target {
		toClose = s.hostPC
		s.hostPC = nil
		s.hostVideoSSRC = 0
	}
	s.hostMu.Unlock()
	if toClose != nil {
		_ = toClose.Close()
	}
}

func (s *SFUServer) CloseHost() {
	s.CloseHostIf(nil)
}

func (s *SFUServer) AddHostICE(cand webrtc.ICECandidateInit) error {
	if strings.TrimSpace(cand.Candidate) == "" {
		return nil
	}
	s.hostMu.Lock()
	pc := s.hostPC
	s.hostMu.Unlock()
	if pc == nil {
		return nil
	}
	return pc.AddICECandidate(cand)
}

func (s *SFUServer) HandleViewerOffer(viewerID, offerSDP string) (string, int, error) {
	if strings.TrimSpace(viewerID) == "" || strings.TrimSpace(offerSDP) == "" {
		return "", -1, errors.New("missing viewerId or offer sdp")
	}

	// Clean any previous session for the same viewerId cleanly first.
	s.CloseViewer(viewerID)

	pc, err := s.newPeerConnection()
	if err != nil {
		return "", -1, err
	}

	videoSender, err := pc.AddTrack(s.hostVideoTrack)
	if err != nil {
		_ = pc.Close()
		return "", -1, fmt.Errorf("viewer add video track: %w", err)
	}
	go s.watchViewerVideoRTCP(videoSender)

	audioSender, err := pc.AddTrack(s.hostAudioTrack)
	if err != nil {
		_ = pc.Close()
		return "", -1, fmt.Errorf("viewer add audio track: %w", err)
	}
	go drainRTCP(audioSender)

	offer := webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  offerSDP,
	}
	if err := pc.SetRemoteDescription(offer); err != nil {
		_ = pc.Close()
		return "", -1, fmt.Errorf("viewer setRemoteDescription: %w", err)
	}

	wantsToSendAudio := sdpAudioWantsSend(offerSDP)
	micSlot := -1

	s.viewersMu.Lock()
	if wantsToSendAudio {
		micSlot = s.allocateMicSlotLocked(viewerID)
	}
	vp := &viewerPeer{
		id:      viewerID,
		pc:      pc,
		micSlot: micSlot,
	}
	s.viewers[viewerID] = vp
	s.viewersMu.Unlock()

	pc.OnTrack(func(track *webrtc.TrackRemote, receiver *webrtc.RTPReceiver) {
		if track.Kind() != webrtc.RTPCodecTypeAudio {
			return
		}
		log.Printf("[IPForCall-SFU] Viewer %s audio track started: codec=%s rate=%d micSlot=%d", viewerID, track.Codec().MimeType, track.Codec().ClockRate, micSlot)
		if micSlot < 0 || micSlot >= MaxViewerMicSlots {
			// Still drain incoming RTP packets cleanly if all 4 slots are full.
			buf := make([]byte, 1500)
			for {
				if _, _, err := track.Read(buf); err != nil {
					return
				}
			}
		}

		slotTrack := s.viewerAudioSlots[micSlot]
		norm := s.slotNorms[micSlot]
		for {
			rtpPkt, _, readErr := track.ReadRTP()
			if readErr != nil {
				return
			}
			norm.Normalize(rtpPkt)
			s.slotPackets[micSlot].Add(1)
			if writeErr := slotTrack.WriteRTP(rtpPkt); writeErr != nil && !errors.Is(writeErr, io.ErrClosedPipe) {
				return
			}
		}
	})

	pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
		switch state {
		case webrtc.ICEConnectionStateConnected:
			go func() {
				s.requestHostKeyframe()
				time.Sleep(800 * time.Millisecond)
				s.requestHostKeyframe()
			}()
		case webrtc.ICEConnectionStateFailed, webrtc.ICEConnectionStateClosed:
			s.closeViewerIf(viewerID, pc)
		}
	})

	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		s.closeViewerIf(viewerID, pc)
		return "", -1, fmt.Errorf("viewer createAnswer: %w", err)
	}

	gatherDone := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(answer); err != nil {
		s.closeViewerIf(viewerID, pc)
		return "", -1, fmt.Errorf("viewer setLocalDescription: %w", err)
	}

	select {
	case <-gatherDone:
	case <-time.After(2 * time.Second):
	}

	local := pc.LocalDescription()
	if local == nil {
		return answer.SDP, micSlot, nil
	}
	return local.SDP, micSlot, nil
}

func (s *SFUServer) AddViewerICE(viewerID string, cand webrtc.ICECandidateInit) error {
	if strings.TrimSpace(cand.Candidate) == "" {
		return nil
	}
	s.viewersMu.Lock()
	vp := s.viewers[viewerID]
	s.viewersMu.Unlock()
	if vp == nil || vp.pc == nil {
		return nil
	}
	return vp.pc.AddICECandidate(cand)
}

func (s *SFUServer) CloseViewer(viewerID string) {
	s.closeViewerIf(viewerID, nil)
}

func (s *SFUServer) closeViewerIf(viewerID string, expectedPC *webrtc.PeerConnection) {
	s.viewersMu.Lock()
	vp, ok := s.viewers[viewerID]
	if !ok || (expectedPC != nil && vp.pc != expectedPC) {
		s.viewersMu.Unlock()
		return
	}
	delete(s.viewers, viewerID)
	if vp.micSlot >= 0 && vp.micSlot < MaxViewerMicSlots && s.slotOwners[vp.micSlot] == viewerID {
		s.slotOwners[vp.micSlot] = ""
	}
	s.viewersMu.Unlock()

	if vp.pc != nil {
		_ = vp.pc.Close()
	}
}

func (s *SFUServer) allocateMicSlotLocked(viewerID string) int {
	for i := 0; i < MaxViewerMicSlots; i++ {
		if s.slotOwners[i] == "" || s.slotOwners[i] == viewerID {
			s.slotOwners[i] = viewerID
			return i
		}
	}
	return -1
}

func (s *SFUServer) requestHostKeyframe() {
	s.pliMu.Lock()
	now := time.Now()
	if now.Sub(s.lastPLI) < 500*time.Millisecond {
		s.pliMu.Unlock()
		return
	}
	s.lastPLI = now
	s.pliMu.Unlock()

	s.hostMu.Lock()
	pc := s.hostPC
	ssrc := s.hostVideoSSRC
	s.hostMu.Unlock()
	if pc == nil || ssrc == 0 {
		return
	}
	_ = pc.WriteRTCP([]rtcp.Packet{
		&rtcp.PictureLossIndication{MediaSSRC: ssrc},
	})
}

func (s *SFUServer) watchViewerVideoRTCP(sender *webrtc.RTPSender) {
	if sender == nil {
		return
	}
	buf := make([]byte, 1500)
	for {
		pkts, _, err := sender.ReadRTCP()
		if err != nil {
			_ = buf
			return
		}
		for _, pkt := range pkts {
			switch pkt.(type) {
			case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
				s.requestHostKeyframe()
			}
		}
	}
}

func drainRTCP(sender *webrtc.RTPSender) {
	if sender == nil {
		return
	}
	for {
		if _, _, err := sender.ReadRTCP(); err != nil {
			return
		}
	}
}

func sdpAudioWantsSend(sdp string) bool {
	lines := strings.Split(strings.ReplaceAll(sdp, "\r\n", "\n"), "\n")
	inAudio := false
	hasAudioDir := false
	for _, raw := range lines {
		line := strings.TrimSpace(raw)
		if strings.HasPrefix(line, "m=") {
			if strings.HasPrefix(line, "m=audio ") {
				inAudio = true
				continue
			}
			if inAudio {
				break
			}
			continue
		}
		if !inAudio {
			continue
		}
		switch line {
		case "a=sendrecv", "a=sendonly":
			return true
		case "a=recvonly", "a=inactive":
			hasAudioDir = true
		}
	}
	return !hasAudioDir
}
