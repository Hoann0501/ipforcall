'use strict';

const assert = require('assert');
const crypto = require('crypto');
const fs = require('fs');
const net = require('net');
const http = require('http');
const os = require('os');
const path = require('path');

process.env.TURN_HOST = 'turn.test.local';
process.env.TURN_PORT = '3478';
process.env.TURN_SECRET = 'unit_test_turn_secret_key';
process.env.MAX_VIEWERS = '2';
process.env.HOST_DEVICE_KEY = 'unit_test_device_key';
process.env.DEFAULT_ROOM_ID = 'phong_init';
process.env.DEFAULT_PIN = '112233';
process.env.ADMIN_PASSWORD = 'admin_init_pw';

const { createAppServer } = require('../server');

function httpRequest(port, method, reqPath, bodyObj, headers = {}) {
  return new Promise((resolve, reject) => {
    const payload = bodyObj ? JSON.stringify(bodyObj) : null;
    const reqHeaders = { ...headers };
    if (payload) {
      reqHeaders['Content-Type'] = 'application/json';
      reqHeaders['Content-Length'] = Buffer.byteLength(payload);
    }
    const req = http.request({
      hostname: '127.0.0.1',
      port,
      path: reqPath,
      method,
      headers: reqHeaders
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let json = null;
        try { json = JSON.parse(text); } catch (e) {}
        resolve({ status: res.statusCode, text, json });
      });
    });
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}

function encodeClientTextFrame(text) {
  const payload = Buffer.from(text, 'utf8');
  const mask = crypto.randomBytes(4);
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.allocUnsafe(2);
    header[0] = 0x81;
    header[1] = 0x80 | len;
  } else {
    header = Buffer.allocUnsafe(4);
    header[0] = 0x81;
    header[1] = 0x80 | 126;
    header.writeUInt16BE(len, 2);
  }
  const masked = Buffer.allocUnsafe(len);
  for (let i = 0; i < len; i++) masked[i] = payload[i] ^ mask[i & 3];
  return Buffer.concat([header, mask, masked]);
}

function connectTestWs(port) {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString('base64');
    const expectedAccept = crypto
      .createHash('sha1')
      .update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
      .digest('base64');

    const socket = net.connect(port, '127.0.0.1');
    let handshakeDone = false;
    let buf = Buffer.alloc(0);
    const queue = [];
    const waiters = [];

    function dispatchMsg(msg) {
      for (let i = 0; i < waiters.length; i++) {
        const w = waiters[i];
        if (!w.fn || w.fn(msg)) {
          waiters.splice(i, 1);
          w.res(msg);
          return;
        }
      }
      queue.push(msg);
    }

    socket.on('connect', () => {
      socket.write([
        'GET /ws/call HTTP/1.1',
        `Host: 127.0.0.1:${port}`,
        'Upgrade: websocket',
        'Connection: Upgrade',
        `Sec-WebSocket-Key: ${key}`,
        'Sec-WebSocket-Version: 13',
        '',
        ''
      ].join('\r\n'));
    });

    socket.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (!handshakeDone) {
        const idx = buf.indexOf('\r\n\r\n');
        if (idx === -1) return;
        const headerStr = buf.subarray(0, idx).toString('utf8');
        assert(headerStr.includes('101 Switching Protocols'), 'Expected 101 upgrade');
        assert(headerStr.includes(expectedAccept), 'Expected valid Sec-WebSocket-Accept');
        handshakeDone = true;
        buf = buf.subarray(idx + 4);
        resolve(client);
      }

      while (buf.length >= 2) {
        const opcode = buf[0] & 0x0f;
        let len = buf[1] & 0x7f;
        let offset = 2;
        if (len === 126) {
          if (buf.length < 4) break;
          len = buf.readUInt16BE(2);
          offset = 4;
        }
        if (buf.length < offset + len) break;
        const payload = buf.subarray(offset, offset + len);
        buf = buf.subarray(offset + len);
        if (opcode === 0x1) {
          dispatchMsg(JSON.parse(payload.toString('utf8')));
        }
      }
    });

    socket.on('error', reject);

    const client = {
      send(obj) {
        socket.write(encodeClientTextFrame(JSON.stringify(obj)));
      },
      nextMessage(predicate, timeoutMs = 2500, label = '') {
        for (let i = 0; i < queue.length; i++) {
          if (!predicate || predicate(queue[i])) {
            return Promise.resolve(queue.splice(i, 1)[0]);
          }
        }
        return new Promise((res, rej) => {
          const timer = setTimeout(() => rej(new Error(`WS message timeout (${label})`)), timeoutMs);
          waiters.push({
            fn: predicate,
            res: (m) => {
              clearTimeout(timer);
              res(m);
            }
          });
        });
      },
      close() {
        socket.destroy();
      }
    };
  });
}

async function startMockSfu() {
  const calls = [];
  const mockServer = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      let body = {};
      try { body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {}; } catch (e) {}
      calls.push({ url: req.url, body });
      res.setHeader('Content-Type', 'application/json');
      if (req.url === '/sfu/host/offer') {
        res.end(JSON.stringify({ ok: true, sdp: 'v=0\r\nm=video 9 RTP/SAVPF 96\r\na=recvonly\r\n' }));
      } else if (req.url === '/sfu/viewer/offer') {
        res.end(JSON.stringify({ ok: true, sdp: 'v=0\r\nm=video 9 RTP/SAVPF 96\r\na=sendonly\r\n', micSlot: 0 }));
      } else if (req.url === '/healthz') {
        res.end(JSON.stringify({ ok: true, service: 'ipforcall-sfu' }));
      } else {
        res.end(JSON.stringify({ ok: true }));
      }
    });
  });
  await new Promise((resolve) => mockServer.listen(0, '127.0.0.1', resolve));
  return { mockServer, sfuUrl: `http://127.0.0.1:${mockServer.address().port}`, calls };
}

async function main() {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ipforcall-test-'));
  const { mockServer, sfuUrl, calls } = await startMockSfu();
  const { server } = createAppServer({ sfuUrl, configStoreOptions: { dataDir: tempDir } });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;

  try {
    // 1. Health check, Viewer & Admin static pages
    const health = await httpRequest(port, 'GET', '/healthz');
    assert.strictEqual(health.status, 200);
    assert.strictEqual(health.json.ok, true);
    assert.strictEqual(health.json.sfuMode, true);
    assert.strictEqual(health.json.hostOnline, false);

    const html = await httpRequest(port, 'GET', '/');
    assert.strictEqual(html.status, 200);
    assert(html.text.includes('IPForCall'));

    const adminHtml = await httpRequest(port, 'GET', '/admin');
    assert.strictEqual(adminHtml.status, 200);
    assert(adminHtml.text.includes('Quản trị'));

    // 2. Host ICE config auth & TURN HMAC
    const badHostIce = await httpRequest(port, 'POST', '/api/host-ice-config', { deviceKey: 'wrong_key' });
    assert.strictEqual(badHostIce.status, 403);

    const okHostIce = await httpRequest(port, 'POST', '/api/host-ice-config', { deviceKey: 'unit_test_device_key' });
    assert.strictEqual(okHostIce.status, 200);
    const turnServer = okHostIce.json.iceServers.find((s) => Array.isArray(s.urls));
    assert(turnServer && turnServer.username && turnServer.credential);
    const expectedCred = crypto
      .createHmac('sha1', process.env.TURN_SECRET)
      .update(turnServer.username)
      .digest('base64');
    assert.strictEqual(turnServer.credential, expectedCred);

    // 3. Viewer ICE config initial credentials
    const badViewerIce = await httpRequest(port, 'POST', '/api/ice-config', { roomId: 'phong_init', pin: '0000' });
    assert.strictEqual(badViewerIce.status, 403);

    const okViewerIce = await httpRequest(port, 'POST', '/api/ice-config', { roomId: 'phong_init', pin: '112233' });
    assert.strictEqual(okViewerIce.status, 200);

    // 4. Admin login, status, change room+pin, change admin password
    const unauthStatus = await httpRequest(port, 'GET', '/api/admin/status');
    assert.strictEqual(unauthStatus.status, 401);

    const badAdminLogin = await httpRequest(port, 'POST', '/api/admin/login', { password: 'wrong' });
    assert.strictEqual(badAdminLogin.status, 403);

    const adminLogin = await httpRequest(port, 'POST', '/api/admin/login', { password: 'admin_init_pw' });
    assert.strictEqual(adminLogin.status, 200);
    const token = adminLogin.json.token;
    assert(token);

    const authHeaders = { Authorization: `Bearer ${token}` };
    const stResp = await httpRequest(port, 'GET', '/api/admin/status', null, authHeaders);
    assert.strictEqual(stResp.status, 200);
    assert.strictEqual(stResp.json.roomId, 'phong_init');

    // 5. Connect host (deviceKey) + viewer, test Standby host-state and remote-control relay
    const host = await connectTestWs(port);
    host.send({ type: 'join', role: 'host', deviceKey: 'unit_test_device_key' });
    const hostJoined = await host.nextMessage((m) => m.type === 'joined', 2500, 'hostJoined');
    assert.strictEqual(hostJoined.role, 'host');

    host.send({
      type: 'host-state',
      state: { standby: true, cameraEnabled: false, micEnabled: false, audioPlaybackEnabled: false, camera: 'front', preset: '1080p30' }
    });

    const viewer1 = await connectTestWs(port);
    viewer1.send({ type: 'join', role: 'viewer', roomId: 'phong_init', pin: '112233' });
    const v1Joined = await viewer1.nextMessage((m) => m.type === 'joined', 2500, 'v1Joined');
    assert.strictEqual(v1Joined.hostOnline, true);
    assert.strictEqual(v1Joined.hostState.standby, true);

    const vJoinedNotice = await host.nextMessage((m) => m.type === 'viewer-joined', 2500, 'vJoinedNotice');
    assert.strictEqual(vJoinedNotice.viewerId, v1Joined.peerId);

    // Remote control while in Standby
    viewer1.send({ type: 'remote-control', action: 'set-media', cameraEnabled: true });
    const rcRecv = await host.nextMessage((m) => m.type === 'remote-control', 2500, 'rcRecv');
    assert.strictEqual(rcRecv.action, 'set-media');
    assert.strictEqual(rcRecv.cameraEnabled, true);

    // Host broadcasts updated host-state
    host.send({
      type: 'host-state',
      state: { standby: false, cameraEnabled: true, micEnabled: false, audioPlaybackEnabled: false }
    });
    const hsRecv = await viewer1.nextMessage((m) => m.type === 'host-state', 2500, 'hsRecv');
    assert.strictEqual(hsRecv.state.cameraEnabled, true);

    // SFU SDP + ICE signaling verification
    host.send({ type: 'offer', targetId: 'sfu', sdp: 'v=0\r\nm=video 9 RTP/SAVPF 96\r\n' });
    const hostSfuAns = await host.nextMessage((m) => m.type === 'answer' && m.fromId === 'sfu', 2500, 'hostSfuAns');
    assert(hostSfuAns.sdp.includes('m=video'));

    viewer1.send({ type: 'viewer-offer', sdp: 'v=0\r\nm=video 9 RTP/SAVPF 96\r\na=recvonly\r\n' });
    const v1SfuAns = await viewer1.nextMessage((m) => m.type === 'viewer-answer', 2500, 'v1SfuAns');
    assert(v1SfuAns.sdp.includes('m=video'));
    assert.strictEqual(v1SfuAns.micSlot, 0);

    host.send({ type: 'ice', targetId: 'sfu', candidate: { candidate: 'candidate:h1', sdpMid: '0', sdpMLineIndex: 0 } });
    viewer1.send({ type: 'ice', candidate: { candidate: 'candidate:v1', sdpMid: '0', sdpMLineIndex: 0 } });
    await new Promise((r) => setTimeout(r, 60));
    assert(calls.some((c) => c.url === '/sfu/host/ice' && c.body.candidate.candidate === 'candidate:h1'), 'Expected /sfu/host/ice');
    assert(calls.some((c) => c.url === '/sfu/viewer/ice' && c.body.viewerId === v1Joined.peerId), 'Expected /sfu/viewer/ice');

    host.send({ type: 'host-close-media' });
    viewer1.send({ type: 'viewer-close-media' });
    await new Promise((r) => setTimeout(r, 60));
    assert(calls.some((c) => c.url === '/sfu/host/close'), 'Expected /sfu/host/close');
    assert(calls.some((c) => c.url === '/sfu/viewer/close' && c.body.viewerId === v1Joined.peerId), 'Expected /sfu/viewer/close');

    // 6. Admin updates room credentials -> kicks viewer1 without disconnecting host
    const updateCreds = await httpRequest(port, 'POST', '/api/admin/room-credentials', {
      roomId: 'phong_vip',
      pin: 'matkhau99',
      disconnectViewers: true
    }, authHeaders);
    assert.strictEqual(updateCreds.status, 200);
    assert.strictEqual(updateCreds.json.kickedViewers, 1);

    const kickedMsg = await viewer1.nextMessage((m) => m.type === 'error', 2500, 'kickedMsg');
    assert.strictEqual(kickedMsg.code, 'CREDENTIALS_CHANGED');
    const leftNotice = await host.nextMessage((m) => m.type === 'viewer-left', 2500, 'leftNotice');
    assert.strictEqual(leftNotice.viewerId, v1Joined.peerId);

    // Old credentials rejected, new credentials accepted
    const oldCredIce = await httpRequest(port, 'POST', '/api/ice-config', { roomId: 'phong_init', pin: '112233' });
    assert.strictEqual(oldCredIce.status, 403);
    const newCredIce = await httpRequest(port, 'POST', '/api/ice-config', { roomId: 'phong_vip', pin: 'matkhau99' });
    assert.strictEqual(newCredIce.status, 200);

    // 7. Max viewers enforcement (MAX_VIEWERS=2) with new credentials
    const viewerA = await connectTestWs(port);
    viewerA.send({ type: 'join', role: 'viewer', roomId: 'phong_vip', pin: 'matkhau99' });
    await viewerA.nextMessage((m) => m.type === 'joined', 2500, 'viewerA');

    const viewerB = await connectTestWs(port);
    viewerB.send({ type: 'join', role: 'viewer', roomId: 'phong_vip', pin: 'matkhau99' });
    await viewerB.nextMessage((m) => m.type === 'joined', 2500, 'viewerB');

    const viewerC = await connectTestWs(port);
    viewerC.send({ type: 'join', role: 'viewer', roomId: 'phong_vip', pin: 'matkhau99' });
    const fullErr = await viewerC.nextMessage((m) => m.type === 'error', 2500, 'fullErr');
    assert.strictEqual(fullErr.code, 'ROOM_FULL');

    // 8. Admin password change
    const chgPass = await httpRequest(port, 'POST', '/api/admin/password', {
      currentPassword: 'admin_init_pw',
      newPassword: 'admin_new_pw'
    }, authHeaders);
    assert.strictEqual(chgPass.status, 200);

    const oldAdminTry = await httpRequest(port, 'POST', '/api/admin/login', { password: 'admin_init_pw' });
    assert.strictEqual(oldAdminTry.status, 403);
    const newAdminTry = await httpRequest(port, 'POST', '/api/admin/login', { password: 'admin_new_pw' });
    assert.strictEqual(newAdminTry.status, 200);

    host.close();
    const offlineNotice = await viewerA.nextMessage((m) => m.type === 'host-offline', 2500, 'offlineNotice');
    assert.strictEqual(offlineNotice.type, 'host-offline');

    viewer1.close();
    viewerA.close();
    viewerB.close();
    viewerC.close();

    console.log('ALL V3 SFU, STANDBY & ADMIN TESTS PASSED!');
  } finally {
    server.close();
    mockServer.close();
    fs.rmSync(tempDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error('TEST FAILED:', err);
  process.exit(1);
});
