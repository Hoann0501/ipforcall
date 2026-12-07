'use strict';

(() => {
  const $ = (id) => document.getElementById(id);

  const lobbyScreen = $('lobbyScreen');
  const stageScreen = $('stageScreen');
  const joinForm = $('joinForm');
  const roomInput = $('roomInput');
  const pinInput = $('pinInput');
  const listenOnlyCheck = $('listenOnlyCheck');
  const lobbyError = $('lobbyError');
  const joinBtn = $('joinBtn');

  const remoteVideo = $('remoteVideo');
  const remoteAudio = $('remoteAudio');
  const standbyOverlay = $('standbyOverlay');
  const standbySpinner = $('standbySpinner');
  const standbyTitle = $('standbyTitle');
  const standbyDesc = $('standbyDesc');
  const standbyQuickActions = $('standbyQuickActions');
  const quickCamBtn = $('quickCamBtn');
  const quickMicBtn = $('quickMicBtn');
  const quickAudioBtn = $('quickAudioBtn');

  const connPill = $('connPill');
  const roomBadge = $('roomBadge');
  const videoStatsEl = $('videoStats');
  const phonePowerPill = $('phonePowerPill');
  const phoneAudioPill = $('phoneAudioPill');
  const phoneStatePill = $('phoneStatePill');
  const unlockAudioBtn = $('unlockAudioBtn');
  const toggleHudBtn = $('toggleHudBtn');
  const bottomBar = $('bottomBar');

  const hostCamBtn = $('hostCamBtn');
  const hostMicBtn = $('hostMicBtn');
  const hostAudioBtn = $('hostAudioBtn');
  const presetSelect = $('presetSelect');

  const micBtn = $('micBtn');
  const micSelect = $('micSelect');
  const micGainSlider = $('micGainSlider');
  const micGainVal = $('micGainVal');
  const volumeSlider = $('volumeSlider');
  const rotateBtn = $('rotateBtn');
  const flipHBtn = $('flipHBtn');
  const flipVBtn = $('flipVBtn');
  const fitBtn = $('fitBtn');
  const fullscreenBtn = $('fullscreenBtn');
  const toastBanner = $('toastBanner');
  const leaveBtn = $('leaveBtn');

  const state = {
    roomId: '',
    pin: '',
    iceServers: [{ urls: 'stun:stun.l.google.com:19302' }],
    ws: null,
    wsPingTimer: null,
    pc: null,
    dc: null,
    remoteVideoTrack: null,
    localStream: null,
    rawMicStream: null,
    micAudioCtx: null,
    micGainNode: null,
    micGain: 1.5,
    micMuted: false,
    hostOnline: false,
    hostState: {
      standby: true,
      cameraEnabled: false,
      micEnabled: false,
      audioPlaybackEnabled: false,
      preset: '1080p30'
    },
    rotation: 0,
    flipH: false,
    flipV: false,
    coverMode: false,
    hudHidden: false,
    offeringSfu: false,
    offeringSfuAt: 0,
    reconnectTimer: null,
    disconnectGraceTimer: null,
    statsTimer: null,
    lastBytesRecv: 0,
    lastStatsTs: 0,
    manualClose: false,
    pendingCandidates: []
  };

  function showToast(msg) {
    toastBanner.textContent = msg;
    toastBanner.classList.remove('hidden');
    clearTimeout(showToast._t);
    showToast._t = setTimeout(() => toastBanner.classList.add('hidden'), 3200);
  }

  function setConnStatus(text, kind) {
    connPill.textContent = text;
    connPill.className = 'pill ' + (kind === 'ok' ? 'pill-ok' : kind === 'err' ? 'pill-err' : 'pill-warn');
  }

  function unlockMobileAudio() {
    if (state.micAudioCtx && state.micAudioCtx.state === 'suspended') {
      state.micAudioCtx.resume().catch(() => {});
    }
    remoteAudio.volume = parseFloat(volumeSlider.value || '1');
    if (remoteAudio.srcObject) {
      remoteAudio.play()
        .then(() => unlockAudioBtn.classList.add('hidden'))
        .catch(() => {});
    }
  }

  function applyVideoTransform() {
    const sx = state.flipH ? -1 : 1;
    const sy = state.flipV ? -1 : 1;
    remoteVideo.style.transform = `rotate(${state.rotation}deg) scaleX(${sx}) scaleY(${sy})`;
  }

  function prefillRoomFromUrl() {
    const url = new URL(window.location.href);
    const qRoom = url.searchParams.get('room');
    const pathMatch = url.pathname.match(/^\/room\/([A-Za-z0-9_-]{2,48})$/);
    if (qRoom) {
      roomInput.value = qRoom;
    } else if (pathMatch) {
      roomInput.value = pathMatch[1];
    }
  }

  function preferH264CodecInSdp(sdp) {
    const lines = sdp.split('\r\n');
    const mLineIdx = lines.findIndex((l) => l.startsWith('m=video '));
    if (mLineIdx === -1) return sdp;

    const h264Payloads = [];
    const baselinePayloads = [];
    const rtxMap = new Map();
    const fmtpMap = new Map();

    for (const line of lines) {
      const m = line.match(/^a=rtpmap:(\d+)\s+H264\//i);
      if (m) h264Payloads.push(m[1]);
      const fmtp = line.match(/^a=fmtp:(\d+)\s+(.*)$/i);
      if (fmtp) {
        fmtpMap.set(fmtp[1], fmtp[2].toLowerCase());
        const rtx = fmtp[2].match(/apt=(\d+)/i);
        if (rtx) rtxMap.set(rtx[1], fmtp[1]);
      }
    }
    if (!h264Payloads.length) return sdp;

    for (const pt of h264Payloads) {
      const f = fmtpMap.get(pt) || '';
      if (f.includes('profile-level-id=42e0') || f.includes('profile-level-id=4200')) {
        baselinePayloads.push(pt);
      }
    }
    const orderedH264 = [...baselinePayloads, ...h264Payloads.filter((pt) => !baselinePayloads.includes(pt))];

    const preferred = [];
    for (const pt of orderedH264) {
      preferred.push(pt);
      if (rtxMap.has(pt)) preferred.push(rtxMap.get(pt));
    }

    const parts = lines[mLineIdx].split(' ');
    const header = parts.slice(0, 3);
    const existing = parts.slice(3);
    const ordered = [
      ...preferred.filter((p) => existing.includes(p)),
      ...existing.filter((p) => !preferred.includes(p))
    ];
    lines[mLineIdx] = [...header, ...ordered].join(' ');
    return lines.join('\r\n');
  }

  function tuneOpusInSdp(sdp) {
    const lines = sdp.split('\r\n');
    let opusPt = null;
    for (const l of lines) {
      const m = l.match(/^a=rtpmap:(\d+)\s+opus\//i);
      if (m) { opusPt = m[1]; break; }
    }
    if (!opusPt) return sdp;
    const prefix = `a=fmtp:${opusPt} `;
    const idx = lines.findIndex((l) => l.startsWith(prefix));
    if (idx !== -1) {
      if (!lines[idx].includes('useinbandfec=')) lines[idx] += ';useinbandfec=1';
      if (!lines[idx].includes('maxaveragebitrate=')) lines[idx] += ';maxaveragebitrate=48000';
      if (!lines[idx].includes('ptime=')) lines[idx] += ';ptime=20';
    }
    return lines.join('\r\n');
  }

  function cleanupMicPipeline() {
    if (state.localStream) {
      state.localStream.getTracks().forEach((t) => t.stop());
      state.localStream = null;
    }
    if (state.rawMicStream) {
      state.rawMicStream.getTracks().forEach((t) => t.stop());
      state.rawMicStream = null;
    }
    if (state.micAudioCtx) {
      try { state.micAudioCtx.close(); } catch (e) {}
      state.micAudioCtx = null;
    }
    state.micGainNode = null;
  }

  async function acquireMicStream(deviceId) {
    if (listenOnlyCheck.checked) return null;
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      showToast('Trình duyệt cần HTTPS để mở Mic (đang ở chế độ chỉ nghe)');
      return null;
    }
    try {
      const constraints = {
        video: false,
        audio: {
          deviceId: deviceId ? { exact: deviceId } : undefined,
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true
        }
      };
      const rawStream = await navigator.mediaDevices.getUserMedia(constraints);
      await refreshMicList();

      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      if (AudioCtx) {
        try {
          const ctx = new AudioCtx();
          if (ctx.state === 'suspended') {
            await ctx.resume().catch(() => {});
          }
          const src = ctx.createMediaStreamSource(rawStream);

          const hpf = ctx.createBiquadFilter();
          hpf.type = 'highpass';
          hpf.frequency.value = 95;

          const gain = ctx.createGain();
          gain.gain.value = state.micGain;

          const comp = ctx.createDynamicsCompressor();
          comp.threshold.value = -18;
          comp.knee.value = 24;
          comp.ratio.value = 10;
          comp.attack.value = 0.002;
          comp.release.value = 0.12;

          const dest = ctx.createMediaStreamDestination();
          src.connect(hpf);
          hpf.connect(gain);
          gain.connect(comp);
          comp.connect(dest);

          state.rawMicStream = rawStream;
          state.micAudioCtx = ctx;
          state.micGainNode = gain;
          return dest.stream;
        } catch (audioErr) {
          // Fallback to raw mic stream if WebAudio pipeline cannot initialize
        }
      }

      state.rawMicStream = rawStream;
      return rawStream;
    } catch (err) {
      showToast('Không lấy được Mic (' + err.name + ') — chuyển sang chỉ nghe');
      micBtn.textContent = 'Không có Mic';
      micBtn.className = 'btn-circle muted';
      return null;
    }
  }

  async function refreshMicList() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) return;
    try {
      const devices = await navigator.mediaDevices.enumerateDevices();
      const mics = devices.filter((d) => d.kind === 'audioinput');
      micSelect.innerHTML = '';
      for (const mic of mics) {
        const opt = document.createElement('option');
        opt.value = mic.deviceId;
        opt.textContent = mic.label || 'Microphone ' + (micSelect.length + 1);
        micSelect.appendChild(opt);
      }
    } catch (e) {}
  }

  function closePeerConnection(skipServerNotify = false) {
    clearInterval(state.statsTimer);
    clearTimeout(state.disconnectGraceTimer);
    state.statsTimer = null;
    state.disconnectGraceTimer = null;
    state.pendingCandidates = [];
    state.offeringSfu = false;
    state.offeringSfuAt = 0;
    const hadPc = Boolean(state.pc);
    if (state.dc) {
      try { state.dc.close(); } catch (e) {}
      state.dc = null;
    }
    if (state.pc) {
      try { state.pc.close(); } catch (e) {}
      state.pc = null;
    }
    if (hadPc && !skipServerNotify && state.ws && state.ws.readyState === WebSocket.OPEN) {
      state.ws.send(JSON.stringify({ type: 'viewer-close-media' }));
    }
    state.remoteVideoTrack = null;
    remoteVideo.srcObject = null;
    remoteAudio.srcObject = null;
    unlockAudioBtn.classList.add('hidden');
  }

  function sendRemoteControl(payload) {
    unlockMobileAudio();
    if (!state.ws || state.ws.readyState !== WebSocket.OPEN) {
      showToast('Chưa kết nối tới máy chủ');
      return false;
    }
    if (!state.hostOnline) {
      showToast('iPhone chưa bật dịch vụ');
      return false;
    }
    state.ws.send(JSON.stringify({
      type: 'remote-control',
      ...payload
    }));
    return true;
  }

  function renderHostControls() {
    const hs = state.hostState || {};
    const camOn = Boolean(hs.cameraEnabled);
    const micOn = Boolean(hs.micEnabled);
    const audioOn = Boolean(hs.audioPlaybackEnabled);

    hostCamBtn.textContent = camOn ? 'Cam iP: Bật' : 'Cam iP: Tắt';
    hostCamBtn.classList.toggle('active-toggle', camOn);

    hostMicBtn.textContent = micOn ? 'Mic iP: Bật' : 'Mic iP: Tắt';
    hostMicBtn.classList.toggle('active-toggle', micOn);

    hostAudioBtn.textContent = audioOn ? 'Loa iP: Bật' : 'Loa iP: Tắt';
    hostAudioBtn.classList.toggle('active-toggle', audioOn);

    quickCamBtn.textContent = camOn ? 'Tắt Camera iPhone' : 'Bật Camera iPhone';
    quickMicBtn.textContent = micOn ? 'Tắt Mic iPhone' : 'Bật Mic iPhone';
    quickAudioBtn.textContent = audioOn ? 'Tắt Loa iPhone' : 'Bật Loa iPhone';

    if (hs.preset && presetSelect.value !== hs.preset) {
      presetSelect.value = hs.preset;
    }

    if (!state.hostOnline) {
      standbyOverlay.classList.remove('hidden');
      standbySpinner.classList.remove('hidden');
      standbyQuickActions.classList.add('hidden');
      standbyTitle.textContent = 'iPhone chưa bật dịch vụ';
      standbyDesc.textContent = 'Mở app IPForCall trên iPhone và nhấn "BẬT DỊCH VỤ" để sẵn sàng nhận lệnh.';
      setConnStatus('iPhone chưa bật', 'warn');
      videoStatsEl.textContent = 'Ngoại tuyến';
      return;
    }

    standbySpinner.classList.add('hidden');
    standbyQuickActions.classList.remove('hidden');

    const anyMedia = camOn || micOn || audioOn;
    if (!anyMedia) {
      closePeerConnection();
      standbyOverlay.classList.remove('hidden');
      standbyTitle.textContent = 'iPhone đang Ngủ đông (Tiết kiệm pin)';
      standbyDesc.textContent = 'Camera, Mic và Loa iPhone đều đang tắt. Bấm nút bên dưới để điều khiển từ xa (hoạt động cả khi khóa máy).';
      setConnStatus('Ngủ đông · Sẵn sàng', 'ok');
      videoStatsEl.textContent = 'Ngủ đông · 0 Mbps';
      return;
    }

    if (state.offeringSfu && Date.now() - state.offeringSfuAt > 10000) {
      state.offeringSfu = false;
    }
    if (!state.pc && !state.offeringSfu && state.ws && state.ws.readyState === WebSocket.OPEN) {
      connectViewerToSfu();
    }
    if (micOn && remoteAudio.srcObject && remoteAudio.paused) {
      remoteAudio.play()
        .then(() => unlockAudioBtn.classList.add('hidden'))
        .catch(() => {});
    }

    if (!camOn) {
      remoteVideo.srcObject = null;
      standbyOverlay.classList.remove('hidden');
      standbyTitle.textContent = 'Camera đang tắt · Đang truyền Âm thanh';
      const activeParts = [];
      if (micOn) activeParts.push('Mic iPhone → Web');
      if (audioOn) activeParts.push('Loa iPhone ← Web');
      standbyDesc.textContent = activeParts.join(' · ') || 'Đang kết nối âm thanh...';
      videoStatsEl.textContent = 'Chỉ âm thanh · 0 FPS';
      if (!state.pc || state.pc.connectionState !== 'connected') {
        setConnStatus('Đang nối âm thanh...', 'warn');
      } else {
        setConnStatus('Âm thanh trực tuyến', 'ok');
      }
      return;
    }

    if (state.remoteVideoTrack && (!remoteVideo.srcObject || remoteVideo.srcObject.getVideoTracks()[0] !== state.remoteVideoTrack)) {
      remoteVideo.muted = true;
      remoteVideo.srcObject = new MediaStream([state.remoteVideoTrack]);
      remoteVideo.play().catch(() => {});
    }
    if (remoteVideo.srcObject && state.pc && state.pc.connectionState === 'connected') {
      standbyOverlay.classList.add('hidden');
      setConnStatus('Trực tuyến HD', 'ok');
    } else {
      standbyOverlay.classList.remove('hidden');
      standbySpinner.classList.remove('hidden');
      standbyTitle.textContent = 'Đang khởi động Camera HD...';
      standbyDesc.textContent = 'Đang thiết lập luồng WebRTC từ iPhone.';
    }
  }

  function applyTelemetry(msg) {
    if (!msg || typeof msg !== 'object') return;
    state.hostState = {
      ...state.hostState,
      ...msg
    };

    const pct = typeof msg.battery === 'number' && msg.battery >= 0 ? Math.round(msg.battery * 100) + '%' : '--';
    const chg = msg.charging ? ' (Sạc)' : '';
    const thermalMap = { nominal: 'Mát', fair: 'Ấm nhẹ', serious: 'Nóng', critical: 'Rất nóng' };
    const thermal = thermalMap[msg.thermal] || msg.thermal || '--';
    phonePowerPill.textContent = `Pin ${pct}${chg} · ${thermal}`;

    const routeType = msg.audioRouteType || '';
    const routeName = msg.audioRouteName || 'Loa ngoài';
    const hasBtBat = typeof msg.btBatteryPercent === 'number' && msg.btBatteryPercent >= 0;
    const btBatTxt = hasBtBat ? ` ${msg.btBatteryPercent}%${msg.btBatteryCharging ? ' (Sạc)' : ''}` : '';
    if (routeType === 'bluetooth') {
      phoneAudioPill.textContent = hasBtBat ? `BT: ${routeName} ·${btBatTxt}` : `BT: ${routeName}`;
    } else {
      phoneAudioPill.textContent = hasBtBat ? `${routeName} · Pin BT:${btBatTxt}` : routeName;
    }

    const net = msg.networkType || '--';
    const modeMap = {
      screen_off: 'Tắt đèn nền',
      background: 'Chạy ngầm / Khóa',
      foreground: 'Đang mở'
    };
    const modeLabel = modeMap[msg.appState] || 'Hoạt động';
    const stTag = msg.standby ? ' · Ngủ đông' : '';
    phoneStatePill.textContent = `${net} · ${modeLabel}${stTag}`;

    renderHostControls();
  }

  function setupDataChannel(dc) {
    state.dc = dc;
    dc.binaryType = 'arraybuffer';

    dc.onmessage = (ev) => {
      if (typeof ev.data !== 'string') return;
      let msg;
      try { msg = JSON.parse(ev.data); } catch (e) { return; }
      if (msg.type === 'telemetry') {
        applyTelemetry(msg);
      } else if (msg.type === 'toast') {
        showToast(msg.message || '');
      }
    };
  }

  function createPeerConnection() {
    closePeerConnection(true);
    const pc = new RTCPeerConnection({ iceServers: state.iceServers });
    state.pc = pc;

    pc.ondatachannel = (ev) => setupDataChannel(ev.channel);

    pc.ontrack = (ev) => {
      if (ev.track.kind === 'video') {
        state.remoteVideoTrack = ev.track;
        if (!state.hostState.cameraEnabled) return;
        remoteVideo.muted = true;
        remoteVideo.srcObject = new MediaStream([ev.track]);
        standbyOverlay.classList.add('hidden');
        remoteVideo.play().catch(() => {});
      } else if (ev.track.kind === 'audio') {
        remoteAudio.srcObject = new MediaStream([ev.track]);
        remoteAudio.volume = parseFloat(volumeSlider.value || '1');
        remoteAudio.play()
          .then(() => unlockAudioBtn.classList.add('hidden'))
          .catch(() => {
            unlockAudioBtn.classList.remove('hidden');
            showToast('Chạm "Chạm mở tiếng" ở góc trên để nghe âm thanh iPhone');
          });
      }
    };

    pc.onicecandidate = (ev) => {
      if (ev.candidate && state.ws && state.ws.readyState === WebSocket.OPEN) {
        state.ws.send(JSON.stringify({
          type: 'ice',
          candidate: {
            candidate: ev.candidate.candidate,
            sdpMid: ev.candidate.sdpMid,
            sdpMLineIndex: ev.candidate.sdpMLineIndex
          }
        }));
      }
    };

    pc.onconnectionstatechange = () => {
      const st = pc.connectionState;
      const anyMedia = state.hostState.cameraEnabled || state.hostState.micEnabled || state.hostState.audioPlaybackEnabled;
      if (!anyMedia) return;

      if (st === 'connected') {
        clearTimeout(state.disconnectGraceTimer);
        state.disconnectGraceTimer = null;
        renderHostControls();
      } else if (st === 'connecting') {
        setConnStatus('Đang nối WebRTC...', 'warn');
      } else if (st === 'disconnected') {
        setConnStatus('Mạng chập chờn...', 'warn');
        if (!state.disconnectGraceTimer) {
          state.disconnectGraceTimer = setTimeout(() => {
            state.disconnectGraceTimer = null;
            if (state.pc && state.pc.connectionState !== 'connected' && state.ws && state.ws.readyState === WebSocket.OPEN) {
              const stillNeeds = state.hostState.cameraEnabled || state.hostState.micEnabled || state.hostState.audioPlaybackEnabled;
              if (stillNeeds) {
                setConnStatus('Đang nối lại SFU...', 'err');
                connectViewerToSfu();
              }
            }
          }, 7000);
        }
      } else if (st === 'failed') {
        clearTimeout(state.disconnectGraceTimer);
        state.disconnectGraceTimer = null;
        setConnStatus('Đang nối lại SFU...', 'err');
        connectViewerToSfu();
      }
    };

    state.lastBytesRecv = 0;
    state.lastStatsTs = 0;
    state.statsTimer = setInterval(async () => {
      if (!state.pc || state.pc.connectionState !== 'connected') return;
      if (!state.hostState.cameraEnabled) return;
      try {
        const stats = await state.pc.getStats();
        let width = 0, height = 0, fps = 0, bytesRecv = 0, ts = 0;
        let selectedPairId = null;
        const candidates = new Map();

        stats.forEach((r) => {
          if (r.type === 'remote-candidate' || r.type === 'local-candidate') candidates.set(r.id, r);
          if (r.type === 'transport' && r.selectedCandidatePairId) selectedPairId = r.selectedCandidatePairId;
          if (r.type === 'inbound-rtp' && r.kind === 'video') {
            width = r.frameWidth || 0;
            height = r.frameHeight || 0;
            fps = Math.min(60, Math.max(0, Math.round(r.framesPerSecond || 0)));
            bytesRecv = r.bytesReceived || 0;
            ts = r.timestamp || Date.now();
          }
        });

        let routeLabel = 'SFU';
        if (selectedPairId && stats.has(selectedPairId)) {
          const pair = stats.get(selectedPairId);
          const localC = candidates.get(pair.localCandidateId);
          const remoteC = candidates.get(pair.remoteCandidateId);
          if ((localC && localC.candidateType === 'relay') || (remoteC && remoteC.candidateType === 'relay')) {
            routeLabel = 'SFU·TURN';
          }
        }

        let kbpsText = '...';
        if (state.lastStatsTs > 0 && ts > state.lastStatsTs && bytesRecv >= state.lastBytesRecv) {
          const kbps = Math.round(((bytesRecv - state.lastBytesRecv) * 8) / (ts - state.lastStatsTs));
          kbpsText = `${(kbps / 1000).toFixed(1)} Mbps`;
        }
        state.lastBytesRecv = bytesRecv;
        state.lastStatsTs = ts;

        if (width && height) {
          videoStatsEl.textContent = `${width}×${height} · ${fps}fps · ${kbpsText} · ${routeLabel}`;
        } else {
          videoStatsEl.textContent = `Đang chờ khung hình · ${routeLabel}`;
        }
      } catch (e) {}
    }, 2000);

    return pc;
  }

  function applyPreferredH264Codecs(videoTransceiver) {
    if (!videoTransceiver || typeof videoTransceiver.setCodecPreferences !== 'function' || !RTCRtpReceiver.getCapabilities) {
      return;
    }
    try {
      const caps = RTCRtpReceiver.getCapabilities('video');
      if (caps && caps.codecs) {
        const isBase = (c) => c.mimeType.toLowerCase() === 'video/h264' && (c.sdpFmtpLine || '').toLowerCase().match(/profile-level-id=42(e0|00)/);
        const h264Base = caps.codecs.filter(isBase);
        const h264Other = caps.codecs.filter((c) => c.mimeType.toLowerCase() === 'video/h264' && !isBase(c));
        const rest = caps.codecs.filter((c) => c.mimeType.toLowerCase() !== 'video/h264');
        if (h264Base.length || h264Other.length) {
          videoTransceiver.setCodecPreferences([...h264Base, ...h264Other, ...rest]);
        }
      }
    } catch (e) {}
  }

  async function connectViewerToSfu() {
    if (!state.hostOnline || !state.ws || state.ws.readyState !== WebSocket.OPEN) return;
    if (state.offeringSfu && Date.now() - state.offeringSfuAt < 10000) return;

    state.offeringSfu = true;
    state.offeringSfuAt = Date.now();
    try {
      const pc = createPeerConnection();
      state.offeringSfu = true;
      state.offeringSfuAt = Date.now();

      const videoTransceiver = pc.addTransceiver('video', { direction: 'recvonly' });
      applyPreferredH264Codecs(videoTransceiver);

      const micTrack = state.localStream ? state.localStream.getAudioTracks()[0] : null;
      if (micTrack) {
        pc.addTransceiver(micTrack, { direction: 'sendrecv', streams: [state.localStream] });
      } else {
        pc.addTransceiver('audio', { direction: 'recvonly' });
      }

      const offer = await pc.createOffer();
      const mungedSdp = tuneOpusInSdp(preferH264CodecInSdp(offer.sdp));
      await pc.setLocalDescription({ type: 'offer', sdp: mungedSdp });

      if (state.ws && state.ws.readyState === WebSocket.OPEN && state.pc === pc) {
        state.ws.send(JSON.stringify({ type: 'viewer-offer', sdp: pc.localDescription.sdp }));
      } else {
        state.offeringSfu = false;
      }
    } catch (err) {
      state.offeringSfu = false;
      showToast('Lỗi tạo kết nối SFU: ' + err.message);
    }
  }

  async function handleViewerAnswer(msg) {
    state.offeringSfu = false;
    state.offeringSfuAt = 0;
    const pc = state.pc;
    if (!pc || !msg.sdp) return;

    await pc.setRemoteDescription({ type: 'answer', sdp: msg.sdp });
    while (state.pendingCandidates.length) {
      const c = state.pendingCandidates.shift();
      try { await pc.addIceCandidate(c); } catch (e) {}
    }
    if (typeof msg.micSlot === 'number' && msg.micSlot === -1 && state.localStream && !state.micMuted) {
      showToast('Hiện đã đủ 4 Mic Web đang nói — bạn vẫn xem HD & nghe rõ');
    }
    renderHostControls();
  }

  async function handleOffer(msg) {
    const pc = createPeerConnection();
    await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });

    const transceivers = pc.getTransceivers();
    const audioTransceiver = transceivers.find(
      (t) => (t.receiver && t.receiver.track && t.receiver.track.kind === 'audio') || t.mid === '1'
    );
    if (audioTransceiver) {
      if (state.localStream) {
        const audioTrack = state.localStream.getAudioTracks()[0];
        if (audioTrack) {
          audioTransceiver.direction = 'sendrecv';
          await audioTransceiver.sender.replaceTrack(audioTrack);
        }
      } else {
        audioTransceiver.direction = 'recvonly';
      }
    } else if (state.localStream) {
      for (const track of state.localStream.getAudioTracks()) {
        pc.addTrack(track, state.localStream);
      }
    }

    const videoTransceiver = transceivers.find(
      (t) => t.receiver && t.receiver.track && t.receiver.track.kind === 'video'
    );
    if (videoTransceiver) {
      videoTransceiver.direction = 'recvonly';
      if (typeof videoTransceiver.setCodecPreferences === 'function' && RTCRtpReceiver.getCapabilities) {
        try {
          const caps = RTCRtpReceiver.getCapabilities('video');
          if (caps && caps.codecs) {
            const isBase = (c) => c.mimeType.toLowerCase() === 'video/h264' && (c.sdpFmtpLine || '').toLowerCase().match(/profile-level-id=42(e0|00)/);
            const h264Base = caps.codecs.filter(isBase);
            const h264Other = caps.codecs.filter((c) => c.mimeType.toLowerCase() === 'video/h264' && !isBase(c));
            const rest = caps.codecs.filter((c) => c.mimeType.toLowerCase() !== 'video/h264');
            if (h264Base.length || h264Other.length) {
              videoTransceiver.setCodecPreferences([...h264Base, ...h264Other, ...rest]);
            }
          }
        } catch (e) {}
      }
    }

    while (state.pendingCandidates.length) {
      const c = state.pendingCandidates.shift();
      try { await pc.addIceCandidate(c); } catch (e) {}
    }

    const answer = await pc.createAnswer();
    const mungedSdp = tuneOpusInSdp(preferH264CodecInSdp(answer.sdp));
    await pc.setLocalDescription({ type: 'answer', sdp: mungedSdp });

    if (state.ws && state.ws.readyState === WebSocket.OPEN) {
      state.ws.send(JSON.stringify({ type: 'answer', sdp: pc.localDescription.sdp }));
    }
  }

  async function handleIce(msg) {
    if (!msg.candidate) return;
    if (!state.pc || !state.pc.remoteDescription) {
      state.pendingCandidates.push(msg.candidate);
      return;
    }
    try {
      await state.pc.addIceCandidate(msg.candidate);
    } catch (e) {}
  }

  function startWsPing() {
    clearInterval(state.wsPingTimer);
    state.wsPingTimer = setInterval(() => {
      if (state.ws && state.ws.readyState === WebSocket.OPEN) {
        state.ws.send(JSON.stringify({ type: 'ping' }));
      }
    }, 20000);
  }

  function connectSignaling() {
    clearTimeout(state.reconnectTimer);
    clearInterval(state.wsPingTimer);
    if (state.ws) {
      try { state.ws.close(); } catch (e) {}
    }

    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(`${proto}//${window.location.host}/ws/call`);
    state.ws = ws;

    ws.onopen = () => {
      startWsPing();
      ws.send(JSON.stringify({
        type: 'join',
        role: 'viewer',
        roomId: state.roomId,
        pin: state.pin
      }));
    };

    ws.onmessage = async (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch (e) { return; }

      if (msg.type === 'pong') return;

      if (msg.type === 'error') {
        state.offeringSfu = false;
        showToast(msg.error || 'Lỗi Signaling');
        if (msg.code === 'INVALID_CREDENTIALS' || msg.code === 'ROOM_FULL' || msg.code === 'CREDENTIALS_CHANGED') {
          leaveRoom(msg.error);
        }
        return;
      }

      if (msg.type === 'joined') {
        state.hostOnline = Boolean(msg.hostOnline);
        if (msg.hostState) {
          applyTelemetry(msg.hostState);
        } else {
          renderHostControls();
        }
        return;
      }

      if (msg.type === 'host-online') {
        state.hostOnline = true;
        renderHostControls();
        return;
      }

      if (msg.type === 'host-offline') {
        state.hostOnline = false;
        closePeerConnection();
        renderHostControls();
        return;
      }

      if (msg.type === 'host-state') {
        state.hostOnline = true;
        applyTelemetry(msg.state);
        return;
      }

      if (msg.type === 'viewer-answer') {
        await handleViewerAnswer(msg);
        return;
      }

      if (msg.type === 'offer') {
        await handleOffer(msg);
        return;
      }

      if (msg.type === 'ice') {
        await handleIce(msg);
      }
    };

    ws.onclose = () => {
      clearInterval(state.wsPingTimer);
      state.wsPingTimer = null;
      if (state.manualClose) return;
      setConnStatus('Đang nối lại máy chủ...', 'warn');
      state.reconnectTimer = setTimeout(connectSignaling, 2200);
    };
  }

  function leaveRoom(errMsg) {
    state.manualClose = true;
    clearTimeout(state.reconnectTimer);
    clearInterval(state.wsPingTimer);
    state.wsPingTimer = null;
    closePeerConnection();
    if (state.ws) {
      try { state.ws.close(); } catch (e) {}
      state.ws = null;
    }
    cleanupMicPipeline();
    state.hostOnline = false;
    stageScreen.classList.add('hidden');
    lobbyScreen.classList.remove('hidden');
    if (errMsg) {
      lobbyError.textContent = errMsg;
      lobbyError.classList.remove('hidden');
    }
  }

  joinForm.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    lobbyError.classList.add('hidden');
    unlockMobileAudio();

    const roomId = roomInput.value.trim();
    const pin = pinInput.value.trim();
    joinBtn.disabled = true;
    joinBtn.textContent = 'Đang xác thực...';

    try {
      const resp = await fetch('/api/ice-config', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ roomId, pin })
      });
      const data = await resp.json();
      if (!resp.ok || !data.ok) {
        throw new Error(data.error || 'Sai tên phòng hoặc mật khẩu phòng.');
      }

      state.roomId = data.roomId;
      state.pin = pin;
      state.iceServers = data.iceServers || state.iceServers;
      state.manualClose = false;

      state.localStream = await acquireMicStream();
      roomBadge.textContent = 'Phòng: ' + state.roomId;
      lobbyScreen.classList.add('hidden');
      stageScreen.classList.remove('hidden');
      connectSignaling();
    } catch (err) {
      lobbyError.textContent = err.message;
      lobbyError.classList.remove('hidden');
    } finally {
      joinBtn.disabled = false;
      joinBtn.textContent = 'Kết nối ngay';
    }
  });

  function toggleHostCamera() {
    const next = !state.hostState.cameraEnabled;
    if (sendRemoteControl({ action: 'set-media', cameraEnabled: next })) {
      showToast(next ? 'Đã gửi lệnh bật Camera iPhone' : 'Đã gửi lệnh tắt Camera iPhone');
    }
  }

  function toggleHostMic() {
    const next = !state.hostState.micEnabled;
    if (sendRemoteControl({ action: 'set-media', micEnabled: next })) {
      showToast(next ? 'Đã gửi lệnh bật Mic iPhone' : 'Đã gửi lệnh tắt Mic iPhone');
    }
  }

  function toggleHostAudio() {
    const next = !state.hostState.audioPlaybackEnabled;
    if (sendRemoteControl({ action: 'set-media', audioPlaybackEnabled: next })) {
      showToast(next ? 'Đã gửi lệnh bật Loa iPhone' : 'Đã gửi lệnh tắt Loa iPhone');
    }
  }

  hostCamBtn.addEventListener('click', toggleHostCamera);
  quickCamBtn.addEventListener('click', toggleHostCamera);
  hostMicBtn.addEventListener('click', toggleHostMic);
  quickMicBtn.addEventListener('click', toggleHostMic);
  hostAudioBtn.addEventListener('click', toggleHostAudio);
  quickAudioBtn.addEventListener('click', toggleHostAudio);
  unlockAudioBtn.addEventListener('click', unlockMobileAudio);

  presetSelect.addEventListener('change', () => {
    if (sendRemoteControl({ action: 'set-preset', value: presetSelect.value })) {
      showToast('Đã đồng bộ chất lượng sang iPhone');
    }
  });

  micBtn.addEventListener('click', () => {
    unlockMobileAudio();
    if (!state.localStream) return;
    state.micMuted = !state.micMuted;
    state.localStream.getAudioTracks().forEach((t) => { t.enabled = !state.micMuted; });
    if (state.rawMicStream) {
      state.rawMicStream.getAudioTracks().forEach((t) => { t.enabled = !state.micMuted; });
    }
    micBtn.textContent = state.micMuted ? 'Mic Web: Tắt' : 'Mic Web: Bật';
    micBtn.className = 'btn-circle ' + (state.micMuted ? 'muted' : 'active');
  });

  micSelect.addEventListener('change', async () => {
    if (!state.localStream) return;
    const prevRaw = state.rawMicStream;
    const prevProcessed = state.localStream;
    const prevCtx = state.micAudioCtx;
    state.rawMicStream = null;
    state.localStream = null;
    state.micAudioCtx = null;
    state.micGainNode = null;

    const newStream = await acquireMicStream(micSelect.value);
    if (!newStream) {
      state.rawMicStream = prevRaw;
      state.localStream = prevProcessed;
      state.micAudioCtx = prevCtx;
      return;
    }
    const newTrack = newStream.getAudioTracks()[0];
    if (!newTrack) return;
    newTrack.enabled = !state.micMuted;
    if (state.pc) {
      const sender = state.pc.getSenders().find((s) => s.track && s.track.kind === 'audio');
      if (sender) await sender.replaceTrack(newTrack);
    }
    if (prevProcessed) prevProcessed.getTracks().forEach((t) => t.stop());
    if (prevRaw) prevRaw.getTracks().forEach((t) => t.stop());
    if (prevCtx) { try { prevCtx.close(); } catch (e) {} }
    state.localStream = newStream;
  });

  micGainSlider.addEventListener('input', () => {
    const g = parseFloat(micGainSlider.value || '1.5');
    state.micGain = g;
    micGainVal.textContent = Math.round(g * 100) + '%';
    if (state.micGainNode) {
      state.micGainNode.gain.value = g;
    }
  });

  volumeSlider.addEventListener('input', () => {
    remoteAudio.volume = parseFloat(volumeSlider.value);
  });

  rotateBtn.addEventListener('click', () => {
    state.rotation = (state.rotation + 90) % 360;
    rotateBtn.textContent = `Xoay ${state.rotation}°`;
    applyVideoTransform();
  });

  flipHBtn.addEventListener('click', () => {
    state.flipH = !state.flipH;
    flipHBtn.classList.toggle('active-toggle', state.flipH);
    applyVideoTransform();
  });

  flipVBtn.addEventListener('click', () => {
    state.flipV = !state.flipV;
    flipVBtn.classList.toggle('active-toggle', state.flipV);
    applyVideoTransform();
  });

  fitBtn.addEventListener('click', () => {
    state.coverMode = !state.coverMode;
    remoteVideo.style.objectFit = state.coverMode ? 'cover' : 'contain';
    fitBtn.textContent = state.coverMode ? 'Lấp đầy' : 'Vừa khung';
  });

  fullscreenBtn.addEventListener('click', () => {
    if (!document.fullscreenElement) {
      stageScreen.requestFullscreen().catch(() => {});
    } else {
      document.exitFullscreen().catch(() => {});
    }
  });

  remoteVideo.addEventListener('dblclick', () => fullscreenBtn.click());

  toggleHudBtn.addEventListener('click', () => {
    state.hudHidden = !state.hudHidden;
    bottomBar.classList.toggle('hidden', state.hudHidden);
    toggleHudBtn.textContent = state.hudHidden ? 'Hiện bảng' : 'Ẩn bảng';
  });

  leaveBtn.addEventListener('click', () => leaveRoom(''));

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && !state.manualClose && !stageScreen.classList.contains('hidden')) {
      if (!state.ws || state.ws.readyState !== WebSocket.OPEN) {
        connectSignaling();
      }
      unlockMobileAudio();
    }
  });

  prefillRoomFromUrl();
})();
