'use strict';

const crypto = require('crypto');

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const MAX_FRAME_BYTES = 4 * 1024 * 1024;
const PING_INTERVAL_MS = 25 * 1000;
const PONG_TIMEOUT_MS = 70 * 1000;

function timingSafeTextEqual(a, b) {
  const ha = crypto.createHash('sha256').update(String(a || ''), 'utf8').digest();
  const hb = crypto.createHash('sha256').update(String(b || ''), 'utf8').digest();
  return crypto.timingSafeEqual(ha, hb);
}

function getHostDeviceKey() {
  const key = String(process.env.HOST_DEVICE_KEY || '').trim();
  return key || 'CHANGE_ME_DEVICE_KEY';
}

function verifyHostDeviceKey(provided) {
  const val = String(provided || '').trim();
  if (!val) return false;
  return timingSafeTextEqual(val, getHostDeviceKey());
}

function getMaxViewers() {
  const parsed = parseInt(process.env.MAX_VIEWERS || '8', 10);
  if (Number.isFinite(parsed) && parsed >= 1 && parsed <= 12) return parsed;
  return 8;
}

function encodeWsFrame(opcode, payloadBuf) {
  const payload = Buffer.isBuffer(payloadBuf) ? payloadBuf : Buffer.from(payloadBuf || '');
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.allocUnsafe(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payload]);
}

function createWsPeer(socket) {
  const peer = {
    id: crypto.randomBytes(8).toString('hex'),
    socket,
    closed: false,
    role: null,
    joined: false,
    lastPongAt: Date.now(),
    buffer: Buffer.alloc(0),
    fragOpcode: null,
    fragChunks: [],
    fragTotalBytes: 0,
    onMessage: null,
    onClose: null
  };

  try {
    socket.setNoDelay(true);
    socket.setKeepAlive(true, 15000);
  } catch (e) {}

  peer.sendFrame = (opcode, payload) => {
    if (peer.closed || socket.destroyed || !socket.writable) return false;
    try {
      return socket.write(encodeWsFrame(opcode, payload));
    } catch (e) {
      return false;
    }
  };

  peer.sendText = (str) => peer.sendFrame(0x1, Buffer.from(String(str), 'utf8'));
  peer.sendJson = (obj) => peer.sendText(JSON.stringify(obj));

  peer.close = (code = 1000, reason = '') => {
    if (peer.closed) return;
    peer.closed = true;
    try {
      if (socket.writable && !socket.destroyed) {
        const reasonBuf = Buffer.from(String(reason).slice(0, 64), 'utf8');
        const closePayload = Buffer.allocUnsafe(2 + reasonBuf.length);
        closePayload.writeUInt16BE(code, 0);
        reasonBuf.copy(closePayload, 2);
        socket.write(encodeWsFrame(0x8, closePayload));
      }
    } catch (e) {}
    try { socket.end(); } catch (e) {}
    setTimeout(() => {
      try { if (!socket.destroyed) socket.destroy(); } catch (e) {}
    }, 500).unref();
    if (typeof peer.onClose === 'function') peer.onClose();
  };

  function processBuffer() {
    while (peer.buffer.length >= 2 && !peer.closed) {
      const b0 = peer.buffer[0];
      const b1 = peer.buffer[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (peer.buffer.length < 4) return;
        payloadLen = peer.buffer.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (peer.buffer.length < 10) return;
        const bigLen = peer.buffer.readBigUInt64BE(2);
        if (bigLen > BigInt(MAX_FRAME_BYTES)) {
          peer.close(1009, 'Frame too large');
          return;
        }
        payloadLen = Number(bigLen);
        offset = 10;
      }

      if (payloadLen > MAX_FRAME_BYTES) {
        peer.close(1009, 'Frame too large');
        return;
      }

      const maskLen = masked ? 4 : 0;
      const totalLen = offset + maskLen + payloadLen;
      if (peer.buffer.length < totalLen) return;

      let maskKey = null;
      if (masked) {
        maskKey = peer.buffer.subarray(offset, offset + 4);
        offset += 4;
      }

      const payload = Buffer.from(peer.buffer.subarray(offset, offset + payloadLen));
      peer.buffer = peer.buffer.subarray(totalLen);

      if (masked && maskKey) {
        for (let i = 0; i < payload.length; i++) {
          payload[i] ^= maskKey[i & 3];
        }
      }

      peer.lastPongAt = Date.now();

      if (opcode === 0x8) {
        peer.close(1000, 'Client close');
        return;
      }
      if (opcode === 0x9) {
        peer.sendFrame(0xA, payload);
        continue;
      }
      if (opcode === 0xA) {
        continue;
      }

      if (opcode === 0x0) {
        if (peer.fragOpcode === null) {
          peer.close(1002, 'Unexpected continuation');
          return;
        }
        peer.fragTotalBytes += payload.length;
        if (peer.fragTotalBytes > MAX_FRAME_BYTES) {
          peer.close(1009, 'Message too large');
          return;
        }
        peer.fragChunks.push(payload);
        if (fin) {
          const full = Buffer.concat(peer.fragChunks);
          const origOpcode = peer.fragOpcode;
          peer.fragOpcode = null;
          peer.fragChunks = [];
          peer.fragTotalBytes = 0;
          if (origOpcode === 0x1 && typeof peer.onMessage === 'function') {
            peer.onMessage(full.toString('utf8'));
          }
        }
        continue;
      }

      if (!fin) {
        peer.fragOpcode = opcode;
        peer.fragChunks = [payload];
        peer.fragTotalBytes = payload.length;
        continue;
      }

      if (opcode === 0x1 && typeof peer.onMessage === 'function') {
        peer.onMessage(payload.toString('utf8'));
      }
    }
  }

  peer.feedHead = (head) => {
    if (!head || !head.length) return;
    peer.buffer = peer.buffer.length ? Buffer.concat([peer.buffer, head]) : Buffer.from(head);
    processBuffer();
  };

  socket.on('data', (chunk) => {
    if (peer.closed) return;
    peer.buffer = peer.buffer.length ? Buffer.concat([peer.buffer, chunk]) : chunk;
    processBuffer();
  });

  socket.on('end', () => {
    peer.close(1000, 'Socket end');
  });

  socket.on('error', () => {
    peer.close(1011, 'Socket error');
  });

  socket.on('close', () => {
    if (!peer.closed) {
      peer.closed = true;
      if (typeof peer.onClose === 'function') peer.onClose();
    }
  });

  return peer;
}

function createSignalingState({ configStore, sfuClient = null }) {
  const peers = new Set();
  const viewers = new Map();
  const sfuOpQueues = new Map();
  let host = null;
  let lastHostState = null;

  function enqueueSfuOp(key, fn) {
    const prev = sfuOpQueues.get(key) || Promise.resolve();
    const next = prev.catch(() => {}).then(fn);
    sfuOpQueues.set(key, next);
    const cleanup = () => {
      if (sfuOpQueues.get(key) === next) {
        sfuOpQueues.delete(key);
      }
    };
    next.then(cleanup, cleanup);
    return next;
  }

  function detachPeer(peer) {
    peers.delete(peer);
    if (!peer.joined) return;

    if (peer.role === 'host' && host === peer) {
      host = null;
      lastHostState = null;
      if (sfuClient && sfuClient.enabled) {
        enqueueSfuOp('host', () => sfuClient.hostClose()).catch(() => {});
      }
      for (const viewer of viewers.values()) {
        viewer.sendJson({ type: 'host-offline' });
      }
    } else if (peer.role === 'viewer' && viewers.has(peer.id)) {
      viewers.delete(peer.id);
      if (sfuClient && sfuClient.enabled) {
        const vId = peer.id;
        enqueueSfuOp('viewer:' + vId, () => sfuClient.viewerClose(vId)).catch(() => {});
      }
      if (host) {
        host.sendJson({ type: 'viewer-left', viewerId: peer.id });
      }
    }

    peer.joined = false;
    peer.role = null;
  }

  function handleJoin(peer, msg) {
    const role = String(msg.role || '').trim().toLowerCase();
    if (role !== 'host' && role !== 'viewer') {
      peer.sendJson({ type: 'error', code: 'INVALID_ROLE', error: 'Vai trò không hợp lệ.' });
      return;
    }

    if (peer.joined) {
      detachPeer(peer);
    }

    if (role === 'host') {
      if (!verifyHostDeviceKey(msg.deviceKey)) {
        peer.sendJson({ type: 'error', code: 'INVALID_DEVICE_KEY', error: 'Device key không hợp lệ.' });
        return;
      }

      if (host && host !== peer) {
        const oldHost = host;
        oldHost.joined = false;
        oldHost.role = null;
        oldHost.sendJson({ type: 'error', code: 'HOST_REPLACED', error: 'iPhone đã mở phiên kết nối mới.' });
        oldHost.close(1000, 'Replaced by new host');
      }

      host = peer;
      peer.role = 'host';
      peer.joined = true;

      const waitingViewers = Array.from(viewers.keys());
      peer.sendJson({
        type: 'joined',
        peerId: peer.id,
        role: 'host',
        hostOnline: true,
        viewers: waitingViewers
      });

      for (const viewer of viewers.values()) {
        viewer.sendJson({ type: 'host-online' });
        peer.sendJson({ type: 'viewer-joined', viewerId: viewer.id });
      }
      return;
    }

    const access = configStore.verifyViewerCredentials(msg.roomId, msg.pin);
    if (!access.ok) {
      peer.sendJson({ type: 'error', code: access.code, error: access.error });
      return;
    }

    const maxViewers = getMaxViewers();
    if (viewers.size >= maxViewers) {
      peer.sendJson({
        type: 'error',
        code: 'ROOM_FULL',
        error: `Phòng đã đạt tối đa ${maxViewers} người xem.`
      });
      return;
    }

    viewers.set(peer.id, peer);
    peer.role = 'viewer';
    peer.joined = true;

    peer.sendJson({
      type: 'joined',
      peerId: peer.id,
      role: 'viewer',
      roomId: access.roomId,
      hostOnline: Boolean(host),
      viewersCount: viewers.size,
      hostState: host ? lastHostState : null
    });

    if (host) {
      host.sendJson({ type: 'viewer-joined', viewerId: peer.id });
    }
  }

  function handleMessage(peer, rawText) {
    let msg;
    try {
      msg = JSON.parse(rawText);
    } catch (e) {
      peer.sendJson({ type: 'error', code: 'BAD_JSON', error: 'Payload JSON không hợp lệ.' });
      return;
    }
    if (!msg || typeof msg !== 'object') return;

    const type = String(msg.type || '');
    if (type === 'ping') {
      peer.sendJson({ type: 'pong', ts: Date.now() });
      return;
    }
    if (type === 'join') {
      handleJoin(peer, msg);
      return;
    }

    if (!peer.joined || !peer.role) {
      peer.sendJson({ type: 'error', code: 'NOT_JOINED', error: 'Chưa xác thực kết nối.' });
      return;
    }

    if (type === 'host-state' && peer.role === 'host') {
      const st = msg.state && typeof msg.state === 'object' ? msg.state : {};
      lastHostState = {
        ...st,
        ts: Date.now()
      };
      for (const viewer of viewers.values()) {
        viewer.sendJson({ type: 'host-state', state: lastHostState });
      }
      return;
    }

    if (type === 'remote-control' && peer.role === 'viewer') {
      if (!host) {
        peer.sendJson({ type: 'error', code: 'HOST_OFFLINE', error: 'iPhone chưa bật dịch vụ.' });
        return;
      }
      host.sendJson({
        ...msg,
        type: 'remote-control',
        fromId: peer.id
      });
      return;
    }

    if (type === 'request-offer' && peer.role === 'viewer') {
      if (host) {
        host.sendJson({ type: 'viewer-joined', viewerId: peer.id });
      }
      return;
    }

    if (type === 'host-close-media' && peer.role === 'host') {
      if (sfuClient && sfuClient.enabled) {
        enqueueSfuOp('host', () => sfuClient.hostClose()).catch(() => {});
      }
      return;
    }

    if (type === 'viewer-close-media' && peer.role === 'viewer') {
      if (sfuClient && sfuClient.enabled) {
        const vId = peer.id;
        enqueueSfuOp('viewer:' + vId, () => sfuClient.viewerClose(vId)).catch(() => {});
      }
      return;
    }

    if (type === 'offer' && peer.role === 'host') {
      const targetId = String(msg.targetId || '');
      if (targetId === 'sfu' && sfuClient && sfuClient.enabled) {
        enqueueSfuOp('host', () => sfuClient.hostOffer(msg.sdp))
          .then((res) => {
            if (!peer.closed && peer.joined && peer.role === 'host') {
              peer.sendJson({ type: 'answer', fromId: 'sfu', sdp: res.sdp });
            }
          })
          .catch((err) => {
            if (!peer.closed) {
              peer.sendJson({ type: 'error', code: 'SFU_ERROR', error: err.message });
            }
          });
        return;
      }
      const target = viewers.get(targetId);
      if (target) {
        target.sendJson({ type: 'offer', fromId: peer.id, sdp: msg.sdp });
      }
      return;
    }

    if (type === 'viewer-offer' && peer.role === 'viewer') {
      if (!sfuClient || !sfuClient.enabled) {
        peer.sendJson({ type: 'error', code: 'SFU_DISABLED', error: 'SFU chưa được bật trên máy chủ.' });
        return;
      }
      const vId = peer.id;
      enqueueSfuOp('viewer:' + vId, () => sfuClient.viewerOffer(vId, msg.sdp))
        .then((res) => {
          if (!peer.closed && peer.joined && peer.role === 'viewer') {
            peer.sendJson({
              type: 'viewer-answer',
              sdp: res.sdp,
              micSlot: typeof res.micSlot === 'number' ? res.micSlot : -1
            });
          }
        })
        .catch((err) => {
          if (!peer.closed) {
            peer.sendJson({ type: 'error', code: 'SFU_ERROR', error: err.message });
          }
        });
      return;
    }

    if (type === 'answer' && peer.role === 'viewer') {
      if (host) {
        host.sendJson({ type: 'answer', fromId: peer.id, sdp: msg.sdp });
      }
      return;
    }

    if (type === 'ice') {
      if (peer.role === 'host') {
        const targetId = String(msg.targetId || '');
        if (targetId === 'sfu' && sfuClient && sfuClient.enabled) {
          sfuClient.hostIce(msg.candidate).catch(() => {});
          return;
        }
        const target = viewers.get(targetId);
        if (target) {
          target.sendJson({ type: 'ice', fromId: peer.id, candidate: msg.candidate });
        }
      } else if (peer.role === 'viewer') {
        if (sfuClient && sfuClient.enabled && !msg.targetId) {
          sfuClient.viewerIce(peer.id, msg.candidate).catch(() => {});
          return;
        }
        if (host) {
          host.sendJson({ type: 'ice', fromId: peer.id, candidate: msg.candidate });
        }
      }
    }
  }

  function kickAllViewers(reason = 'Thông tin phòng đã thay đổi.') {
    const list = Array.from(viewers.values());
    for (const viewer of list) {
      viewers.delete(viewer.id);
      viewer.joined = false;
      viewer.role = null;
      if (sfuClient && sfuClient.enabled) {
        const vId = viewer.id;
        enqueueSfuOp('viewer:' + vId, () => sfuClient.viewerClose(vId)).catch(() => {});
      }
      viewer.sendJson({
        type: 'error',
        code: 'CREDENTIALS_CHANGED',
        error: reason
      });
      if (host) {
        host.sendJson({ type: 'viewer-left', viewerId: viewer.id });
      }
      viewer.close(4001, 'Room credentials changed');
    }
    return list.length;
  }

  function attachSignaling(server) {
    const keepaliveTimer = setInterval(() => {
      const now = Date.now();
      for (const peer of peers) {
        if (peer.closed) {
          peers.delete(peer);
          continue;
        }
        if (now - peer.lastPongAt > PONG_TIMEOUT_MS) {
          peer.close(1001, 'Ping timeout');
          continue;
        }
        peer.sendFrame(0x9, Buffer.from('hb'));
      }
    }, PING_INTERVAL_MS);
    if (typeof keepaliveTimer.unref === 'function') keepaliveTimer.unref();

    server.on('upgrade', (req, socket, head) => {
      try {
        const fullUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
        if (fullUrl.pathname !== '/ws/call') {
          socket.write('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
          socket.destroy();
          return;
        }

        const wsKey = req.headers['sec-websocket-key'];
        if (!wsKey) {
          socket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
          socket.destroy();
          return;
        }

        const accept = crypto.createHash('sha1').update(wsKey + WS_GUID).digest('base64');
        socket.write([
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Accept: ${accept}`,
          '',
          ''
        ].join('\r\n'));

        const peer = createWsPeer(socket);
        peers.add(peer);
        peer.onMessage = (text) => handleMessage(peer, text);
        peer.onClose = () => detachPeer(peer);

        if (head && head.length > 0) {
          peer.feedHead(head);
        }
      } catch (err) {
        try {
          socket.write('HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n');
          socket.destroy();
        } catch (e) {}
      }
    });

    return () => clearInterval(keepaliveTimer);
  }

  function getStats() {
    const hostOnline = Boolean(host);
    const hostStandby = hostOnline
      ? (lastHostState ? Boolean(lastHostState.standby) : true)
      : false;
    return {
      hostOnline,
      viewersCount: viewers.size,
      peers: peers.size,
      hostStandby,
      lastHostState
    };
  }

  return {
    attachSignaling,
    verifyHostDeviceKey,
    kickAllViewers,
    getStats
  };
}

module.exports = {
  createSignalingState,
  verifyHostDeviceKey
};
