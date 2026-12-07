'use strict';

const crypto = require('crypto');
const fs = require('fs');
const path = require('path');

const ADMIN_TOKEN_TTL_MS = 24 * 60 * 60 * 1000;
const RATE_WINDOW_MS = 5 * 60 * 1000;
const MAX_FAILED_ATTEMPTS = 12;

function hashSecret(secret) {
  const salt = crypto.randomBytes(16).toString('hex');
  const derived = crypto.scryptSync(String(secret), salt, 32).toString('hex');
  return `${salt}:${derived}`;
}

function verifySecret(secret, stored) {
  if (!stored || typeof stored !== 'string' || !stored.includes(':')) return false;
  const [salt, expectedHex] = stored.split(':');
  if (!salt || !expectedHex) return false;
  try {
    const derivedBuf = crypto.scryptSync(String(secret), salt, 32);
    const expectedBuf = Buffer.from(expectedHex, 'hex');
    if (derivedBuf.length !== expectedBuf.length) return false;
    return crypto.timingSafeEqual(derivedBuf, expectedBuf);
  } catch (e) {
    return false;
  }
}

function timingSafeTextEqual(a, b) {
  const ha = crypto.createHash('sha256').update(String(a || ''), 'utf8').digest();
  const hb = crypto.createHash('sha256').update(String(b || ''), 'utf8').digest();
  return crypto.timingSafeEqual(ha, hb);
}

function sanitizeRoomId(raw) {
  const val = String(raw || '').trim();
  if (!/^[A-Za-z0-9_-]{2,48}$/.test(val)) return null;
  return val;
}

function createConfigStore(options = {}) {
  const dataDir = options.dataDir || path.join(__dirname, 'data');
  const configPath = options.configPath || path.join(dataDir, 'access-config.json');
  const defaultRoomId = sanitizeRoomId(options.defaultRoomId || process.env.DEFAULT_ROOM_ID || 'phong1') || 'phong1';
  const defaultPinRaw = String(options.defaultPin || process.env.DEFAULT_PIN || '123456').trim();
  const defaultPin = defaultPinRaw.length >= 4 ? defaultPinRaw : '123456';
  const defaultAdminRaw = String(options.defaultAdminPassword || process.env.ADMIN_PASSWORD || 'change_me_admin').trim();
  const defaultAdminPassword = defaultAdminRaw.length >= 6 ? defaultAdminRaw : 'change_me_admin';

  const rateBuckets = new Map();

  function loadOrInitConfig() {
    fs.mkdirSync(path.dirname(configPath), { recursive: true });
    if (fs.existsSync(configPath)) {
      try {
        const parsed = JSON.parse(fs.readFileSync(configPath, 'utf8'));
        if (parsed && parsed.roomId && parsed.roomPinHash && parsed.adminPasswordHash) {
          if (!parsed.tokenSecret) {
            parsed.tokenSecret = crypto.randomBytes(32).toString('hex');
            saveConfig(parsed);
          }
          return parsed;
        }
      } catch (e) {}
    }

    const initial = {
      roomId: defaultRoomId,
      roomPinHash: hashSecret(defaultPin),
      adminPasswordHash: hashSecret(defaultAdminPassword),
      tokenSecret: crypto.randomBytes(32).toString('hex'),
      updatedAt: new Date().toISOString()
    };
    saveConfig(initial);
    return initial;
  }

  function saveConfig(cfg) {
    fs.mkdirSync(path.dirname(configPath), { recursive: true });
    const tmpPath = `${configPath}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(cfg, null, 2), { encoding: 'utf8', mode: 0o600 });
    fs.renameSync(tmpPath, configPath);
  }

  let config = loadOrInitConfig();

  function getSigningSecret() {
    return String(process.env.ADMIN_TOKEN_SECRET || process.env.TURN_SECRET || config.tokenSecret);
  }

  function checkRateLimit(bucket, ip) {
    const key = `${bucket}:${ip || 'unknown'}`;
    const now = Date.now();
    const rec = rateBuckets.get(key);
    if (!rec) return { allowed: true, retryAfterSec: 0 };
    if (now - rec.firstAt > RATE_WINDOW_MS) {
      rateBuckets.delete(key);
      return { allowed: true, retryAfterSec: 0 };
    }
    if (rec.count >= MAX_FAILED_ATTEMPTS) {
      const retryAfterSec = Math.max(1, Math.ceil((RATE_WINDOW_MS - (now - rec.firstAt)) / 1000));
      return { allowed: false, retryAfterSec };
    }
    return { allowed: true, retryAfterSec: 0 };
  }

  function recordAuthFailure(bucket, ip) {
    const key = `${bucket}:${ip || 'unknown'}`;
    const now = Date.now();
    const rec = rateBuckets.get(key);
    if (!rec || now - rec.firstAt > RATE_WINDOW_MS) {
      rateBuckets.set(key, { count: 1, firstAt: now });
      return;
    }
    rec.count += 1;
  }

  function clearRateLimit(bucket, ip) {
    rateBuckets.delete(`${bucket}:${ip || 'unknown'}`);
  }

  function verifyViewerCredentials(roomIdRaw, pinRaw) {
    const roomId = sanitizeRoomId(roomIdRaw);
    const pin = String(pinRaw || '').trim();
    const roomMatch = Boolean(roomId) && timingSafeTextEqual(roomId, config.roomId);
    const pinMatch = pin.length >= 4 && verifySecret(pin, config.roomPinHash);
    if (!roomMatch || !pinMatch) {
      return {
        ok: false,
        code: 'INVALID_CREDENTIALS',
        error: 'Sai tên phòng hoặc mật khẩu phòng.'
      };
    }
    return { ok: true, roomId: config.roomId };
  }

  function verifyAdminPassword(passwordRaw) {
    const password = String(passwordRaw || '').trim();
    if (password.length < 4) return false;
    return verifySecret(password, config.adminPasswordHash);
  }

  function updateRoomCredentials(roomIdRaw, pinRaw) {
    const nextRoomId = sanitizeRoomId(roomIdRaw);
    const nextPin = String(pinRaw || '').trim();
    if (!nextRoomId) {
      return { ok: false, error: 'Tên phòng chỉ gồm chữ, số, _, - (2–48 ký tự).' };
    }
    if (nextPin.length < 4 || nextPin.length > 64) {
      return { ok: false, error: 'Mật khẩu phòng phải dài từ 4 đến 64 ký tự.' };
    }
    config = {
      ...config,
      roomId: nextRoomId,
      roomPinHash: hashSecret(nextPin),
      updatedAt: new Date().toISOString()
    };
    saveConfig(config);
    return { ok: true, roomId: config.roomId, updatedAt: config.updatedAt };
  }

  function updateAdminPassword(newPasswordRaw) {
    const nextPass = String(newPasswordRaw || '').trim();
    if (nextPass.length < 6 || nextPass.length > 128) {
      return { ok: false, error: 'Mật khẩu Admin mới phải từ 6 đến 128 ký tự.' };
    }
    config = {
      ...config,
      adminPasswordHash: hashSecret(nextPass),
      updatedAt: new Date().toISOString()
    };
    saveConfig(config);
    return { ok: true, updatedAt: config.updatedAt };
  }

  function getPublicConfig() {
    return {
      roomId: config.roomId,
      updatedAt: config.updatedAt
    };
  }

  function createAdminToken() {
    const payload = Buffer.from(
      JSON.stringify({
        sub: 'admin',
        iat: Date.now(),
        exp: Date.now() + ADMIN_TOKEN_TTL_MS,
        nonce: crypto.randomBytes(8).toString('hex')
      }),
      'utf8'
    ).toString('base64url');
    const sig = crypto
      .createHmac('sha256', getSigningSecret())
      .update(payload)
      .digest('base64url');
    return `${payload}.${sig}`;
  }

  function verifyAdminToken(tokenRaw) {
    if (!tokenRaw || typeof tokenRaw !== 'string') return false;
    const parts = tokenRaw.split('.');
    if (parts.length !== 2) return false;
    const [payloadB64, sigB64] = parts;
    if (!payloadB64 || !sigB64) return false;

    const expectedSig = crypto
      .createHmac('sha256', getSigningSecret())
      .update(payloadB64)
      .digest('base64url');
    if (!timingSafeTextEqual(sigB64, expectedSig)) return false;

    try {
      const payload = JSON.parse(Buffer.from(payloadB64, 'base64url').toString('utf8'));
      if (payload.sub !== 'admin' || typeof payload.exp !== 'number') return false;
      return Date.now() < payload.exp;
    } catch (e) {
      return false;
    }
  }

  return {
    verifyViewerCredentials,
    verifyAdminPassword,
    updateRoomCredentials,
    updateAdminPassword,
    getPublicConfig,
    createAdminToken,
    verifyAdminToken,
    checkRateLimit,
    recordAuthFailure,
    clearRateLimit,
    sanitizeRoomId
  };
}

module.exports = {
  createConfigStore,
  sanitizeRoomId
};
