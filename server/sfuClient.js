'use strict';

const http = require('http');
const https = require('https');

function createSfuClient(options = {}) {
  const rawUrl = options.sfuUrl !== undefined
    ? String(options.sfuUrl || '').trim()
    : String(process.env.SFU_URL || 'http://127.0.0.1:8789').trim();

  const lower = rawUrl.toLowerCase();
  const enabled = Boolean(rawUrl) && lower !== 'disabled' && lower !== 'off' && lower !== 'none' && lower !== 'false';
  const baseUrl = enabled ? rawUrl.replace(/\/+$/, '') : '';
  const timeoutMs = Math.max(1500, parseInt(options.timeoutMs || '8000', 10) || 8000);

  function requestJson(method, reqPath, bodyObj = null) {
    if (!enabled) {
      return Promise.reject(new Error('SFU client is disabled'));
    }

    return new Promise((resolve, reject) => {
      let parsed;
      try {
        parsed = new URL(baseUrl + reqPath);
      } catch (err) {
        reject(err);
        return;
      }

      const transport = parsed.protocol === 'https:' ? https : http;
      const payload = bodyObj ? Buffer.from(JSON.stringify(bodyObj), 'utf8') : null;
      const headers = {};
      if (payload) {
        headers['Content-Type'] = 'application/json';
        headers['Content-Length'] = payload.length;
      }

      const req = transport.request({
        hostname: parsed.hostname,
        port: parsed.port || (parsed.protocol === 'https:' ? 443 : 80),
        path: parsed.pathname + parsed.search,
        method,
        headers,
        timeout: timeoutMs
      }, (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let json = null;
          try { json = text ? JSON.parse(text) : {}; } catch (e) {}
          if (res.statusCode >= 400 || !json || json.ok === false) {
            const msg = (json && json.error) ? json.error : `SFU HTTP ${res.statusCode}`;
            reject(new Error(msg));
            return;
          }
          resolve(json);
        });
      });

      req.on('timeout', () => {
        req.destroy(new Error(`SFU request timeout (${reqPath})`));
      });
      req.on('error', reject);
      if (payload) req.write(payload);
      req.end();
    });
  }

  return {
    enabled,
    baseUrl,
    getHealth: () => requestJson('GET', '/healthz'),
    hostOffer: (sdp) => requestJson('POST', '/sfu/host/offer', { sdp }),
    hostIce: (candidate) => requestJson('POST', '/sfu/host/ice', { candidate }),
    hostClose: () => requestJson('POST', '/sfu/host/close', {}),
    viewerOffer: (viewerId, sdp) => requestJson('POST', '/sfu/viewer/offer', { viewerId, sdp }),
    viewerIce: (viewerId, candidate) => requestJson('POST', '/sfu/viewer/ice', { viewerId, candidate }),
    viewerClose: (viewerId) => requestJson('POST', '/sfu/viewer/close', { viewerId })
  };
}

module.exports = { createSfuClient };
