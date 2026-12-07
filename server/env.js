'use strict';

const fs = require('fs');
const path = require('path');

/**
 * Loads key=value pairs from server/.env without overriding existing environment variables.
 */
function loadEnv(envPath) {
  const targetPath = envPath || path.join(__dirname, '.env');
  if (!fs.existsSync(targetPath)) return;

  const raw = fs.readFileSync(targetPath, 'utf8');
  const lines = raw.split(/\r?\n/);
  for (const line of lines) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith('#')) continue;
    const eqIndex = trimmed.indexOf('=');
    if (eqIndex <= 0) continue;

    const key = trimmed.slice(0, eqIndex).trim();
    let value = trimmed.slice(eqIndex + 1).trim();
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }
    if (process.env[key] === undefined) {
      process.env[key] = value;
    }
  }
}

module.exports = { loadEnv };
