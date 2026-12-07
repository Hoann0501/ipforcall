'use strict';

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { loadEnv } = require('./env');
const { createConfigStore } = require('./configStore');
const { createSignalingState } = require('./signaling');
const { createSfuClient } = require('./sfuClient');

loadEnv();

const PUBLIC_DIR = path.join(__dirname, 'public');
const MIME_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon'
};

function sendJson(res, statusCode, data) {
  const body = JSON.stringify(data);
  res.statusCode = statusCode;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(body);
}

function getClientIp(req) {
  const xff = req.headers['x-forwarded-for'];
  if (typeof xff === 'string' && xff.trim()) {
    return xff.split(',')[0].trim();
  }
  const realIp = req.headers['x-real-ip'];
  if (typeof realIp === 'string' && realIp.trim()) {
    return realIp.trim();
  }
  return (req.socket && req.socket.remoteAddress) || 'unknown';
}

function getBearerToken(req) {
  const auth = String(req.headers.authorization || '');
  if (!auth.toLowerCase().startsWith('bearer ')) return null;
  return auth.slice(7).trim() || null;
}

function readJsonBody(req, maxBytes = 64 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        reject(new Error('PAYLOAD_TOO_LARGE'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      try {
        const text = Buffer.concat(chunks).toString('utf8');
        resolve(text ? JSON.parse(text) : {});
      } catch (e) {
        reject(new Error('BAD_JSON'));
      }
    });
    req.on('error', reject);
  });
}

function buildIceServers(sessionId) {
  const iceServers = [
    { urls: 'stun:stun.l.google.com:19302' },
    { urls: 'stun:stun.cloudflare.com:3478' }
  ];

  const turnHost = String(process.env.TURN_HOST || '').trim();
  const turnPort = String(process.env.TURN_PORT || '3478').trim();
  const turnSecret = String(process.env.TURN_SECRET || '').trim();
  const ttlSec = Math.max(300, parseInt(process.env.TURN_TTL_SECONDS || '43200', 10) || 43200);

  if (turnHost && turnSecret && turnSecret !== 'CHANGE_ME_STRONG_SECRET') {
    const expiry = Math.floor(Date.now() / 1000) + ttlSec;
    const username = `${expiry}:${sessionId}`;
    const credential = crypto
      .createHmac('sha1', turnSecret)
      .update(username)
      .digest('base64');

    iceServers.push({
      urls: [
        `turn:${turnHost}:${turnPort}?transport=udp`,
        `turn:${turnHost}:${turnPort}?transport=tcp`
      ],
      username,
      credential
    });
  }

  return iceServers;
}

function serveStaticFile(res, filePath) {
  fs.readFile(filePath, (err, content) => {
    if (err) {
      res.statusCode = 404;
      res.end('Not Found');
      return;
    }
    const ext = path.extname(filePath).toLowerCase();
    res.statusCode = 200;
    res.setHeader('Content-Type', MIME_TYPES[ext] || 'application/octet-stream');
    const noCache = ext === '.html' || ext === '.js' || ext === '.css';
    res.setHeader('Cache-Control', noCache ? 'no-cache, no-store, must-revalidate' : 'public, max-age=300');
    res.end(content);
  });
}

function createAppServer(options = {}) {
  const configStore = options.configStore || createConfigStore(options.configStoreOptions);
  const sfuClient = options.sfuClient || createSfuClient({ sfuUrl: options.sfuUrl });
  const signaling = createSignalingState({ configStore, sfuClient });
  const startedAt = Date.now();

  const server = http.createServer(async (req, res) => {
    try {
      const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
      const pathname = reqUrl.pathname;
      const clientIp = getClientIp(req);

      res.setHeader('X-Content-Type-Options', 'nosniff');
      res.setHeader('X-Frame-Options', 'DENY');
      res.setHeader('Referrer-Policy', 'no-referrer');

      if (req.method === 'GET' && pathname === '/healthz') {
        const stats = signaling.getStats();
        let sfuStats = null;
        if (sfuClient && sfuClient.enabled) {
          try {
            sfuStats = await sfuClient.getHealth();
          } catch (e) {}
        }
        return sendJson(res, 200, {
          ok: true,
          service: 'ipforcall',
          uptimeSec: Math.floor((Date.now() - startedAt) / 1000),
          sfuMode: Boolean(sfuClient && sfuClient.enabled),
          hostOnline: stats.hostOnline,
          viewersCount: stats.viewersCount,
          hostStandby: stats.hostStandby,
          sfu: sfuStats ? {
            hostConnected: Boolean(sfuStats.hostConnected),
            viewersCount: sfuStats.viewersCount || 0,
            activeMicSlots: sfuStats.activeMicSlots || 0,
            videoPackets: sfuStats.videoPackets || 0,
            audioPackets: sfuStats.audioPackets || 0,
            slotPackets: sfuStats.slotPackets || [0, 0, 0, 0]
          } : null
        });
      }

      if (req.method === 'POST' && pathname === '/api/ice-config') {
        const rl = configStore.checkRateLimit('viewer', clientIp);
        if (!rl.allowed) {
          return sendJson(res, 429, {
            ok: false,
            code: 'RATE_LIMITED',
            error: `Quá nhiều lần thử sai. Vui lòng chờ ${rl.retryAfterSec}s.`
          });
        }

        let body;
        try {
          body = await readJsonBody(req);
        } catch (err) {
          const code = err.message === 'PAYLOAD_TOO_LARGE' ? 413 : 400;
          return sendJson(res, code, { ok: false, error: 'Dữ liệu JSON không hợp lệ.' });
        }

        const access = configStore.verifyViewerCredentials(body.roomId, body.pin);
        if (!access.ok) {
          configStore.recordAuthFailure('viewer', clientIp);
          return sendJson(res, 403, { ok: false, code: access.code, error: access.error });
        }

        configStore.clearRateLimit('viewer', clientIp);
        return sendJson(res, 200, {
          ok: true,
          roomId: access.roomId,
          iceServers: buildIceServers(access.roomId)
        });
      }

      if (req.method === 'POST' && pathname === '/api/host-ice-config') {
        let body;
        try {
          body = await readJsonBody(req);
        } catch (err) {
          const code = err.message === 'PAYLOAD_TOO_LARGE' ? 413 : 400;
          return sendJson(res, code, { ok: false, error: 'Dữ liệu JSON không hợp lệ.' });
        }

        if (!signaling.verifyHostDeviceKey(body.deviceKey)) {
          return sendJson(res, 403, { ok: false, code: 'INVALID_DEVICE_KEY', error: 'Device key không hợp lệ.' });
        }

        return sendJson(res, 200, {
          ok: true,
          iceServers: buildIceServers('ios_host')
        });
      }

      if (req.method === 'POST' && pathname === '/api/admin/login') {
        const rl = configStore.checkRateLimit('admin', clientIp);
        if (!rl.allowed) {
          return sendJson(res, 429, {
            ok: false,
            code: 'RATE_LIMITED',
            error: `Quá nhiều lần đăng nhập sai. Vui lòng chờ ${rl.retryAfterSec}s.`
          });
        }

        let body;
        try {
          body = await readJsonBody(req);
        } catch (err) {
          return sendJson(res, 400, { ok: false, error: 'Dữ liệu JSON không hợp lệ.' });
        }

        if (!configStore.verifyAdminPassword(body.password)) {
          configStore.recordAuthFailure('admin', clientIp);
          return sendJson(res, 403, { ok: false, code: 'INVALID_ADMIN_PASSWORD', error: 'Sai mật khẩu Admin.' });
        }

        configStore.clearRateLimit('admin', clientIp);
        return sendJson(res, 200, {
          ok: true,
          token: configStore.createAdminToken()
        });
      }

      if (pathname.startsWith('/api/admin/')) {
        const token = getBearerToken(req);
        if (!configStore.verifyAdminToken(token)) {
          return sendJson(res, 401, { ok: false, code: 'UNAUTHORIZED', error: 'Phiên Admin hết hạn hoặc chưa đăng nhập.' });
        }

        if (req.method === 'GET' && pathname === '/api/admin/status') {
          const pub = configStore.getPublicConfig();
          const stats = signaling.getStats();
          return sendJson(res, 200, {
            ok: true,
            roomId: pub.roomId,
            updatedAt: pub.updatedAt,
            stats: {
              hostOnline: stats.hostOnline,
              viewersCount: stats.viewersCount,
              hostStandby: stats.hostStandby,
              uptimeSec: Math.floor((Date.now() - startedAt) / 1000)
            },
            hostState: stats.lastHostState
          });
        }

        if (req.method === 'POST' && pathname === '/api/admin/room-credentials') {
          let body;
          try {
            body = await readJsonBody(req);
          } catch (err) {
            return sendJson(res, 400, { ok: false, error: 'Dữ liệu JSON không hợp lệ.' });
          }

          const updated = configStore.updateRoomCredentials(body.roomId, body.pin);
          if (!updated.ok) {
            return sendJson(res, 400, { ok: false, error: updated.error });
          }

          let kickedViewers = 0;
          if (body.disconnectViewers !== false) {
            kickedViewers = signaling.kickAllViewers('Tên phòng hoặc mật khẩu đã được Admin thay đổi.');
          }

          return sendJson(res, 200, {
            ok: true,
            roomId: updated.roomId,
            updatedAt: updated.updatedAt,
            kickedViewers
          });
        }

        if (req.method === 'POST' && pathname === '/api/admin/password') {
          let body;
          try {
            body = await readJsonBody(req);
          } catch (err) {
            return sendJson(res, 400, { ok: false, error: 'Dữ liệu JSON không hợp lệ.' });
          }

          if (!configStore.verifyAdminPassword(body.currentPassword)) {
            return sendJson(res, 403, { ok: false, error: 'Mật khẩu Admin hiện tại không đúng.' });
          }

          const updated = configStore.updateAdminPassword(body.newPassword);
          if (!updated.ok) {
            return sendJson(res, 400, { ok: false, error: updated.error });
          }

          return sendJson(res, 200, {
            ok: true,
            updatedAt: updated.updatedAt
          });
        }
      }

      if (req.method === 'GET' || req.method === 'HEAD') {
        if (pathname === '/admin' || pathname === '/admin/') {
          return serveStaticFile(res, path.join(PUBLIC_DIR, 'admin.html'));
        }
        if (pathname === '/' || pathname.startsWith('/room/')) {
          return serveStaticFile(res, path.join(PUBLIC_DIR, 'index.html'));
        }

        const safeRel = path.normalize(pathname).replace(/^(\.\.[/\\])+/, '').replace(/^[/\\]+/, '');
        const candidate = path.resolve(PUBLIC_DIR, safeRel);
        if (!candidate.startsWith(PUBLIC_DIR + path.sep)) {
          res.statusCode = 403;
          res.end('Forbidden');
          return;
        }
        if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
          return serveStaticFile(res, candidate);
        }
      }

      res.statusCode = 404;
      res.end('Not Found');
    } catch (err) {
      console.error('[IPFORCALL HTTP ERROR]', err);
      if (!res.headersSent) {
        sendJson(res, 500, { ok: false, error: 'Internal Server Error' });
      }
    }
  });

  const stopKeepalive = signaling.attachSignaling(server);
  server.on('close', stopKeepalive);

  return { server, signaling, configStore };
}

if (require.main === module) {
  const port = parseInt(process.env.PORT || '8788', 10);
  const bindHost = process.env.BIND_HOST || '127.0.0.1';
  const publicDomain = process.env.PUBLIC_DOMAIN || 'localhost';

  const { server } = createAppServer();
  server.listen(port, bindHost, () => {
    console.log(`[IPForCall] Listening on http://${bindHost}:${port} (Public: https://${publicDomain})`);
  });

  function shutdown(signal) {
    console.log(`[IPForCall] Received ${signal}, closing...`);
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(1), 3000).unref();
  }
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));
}

module.exports = { createAppServer, buildIceServers };
