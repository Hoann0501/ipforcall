'use strict';

(() => {
  const $ = (id) => document.getElementById(id);
  const TOKEN_KEY = 'ipforcall_admin_token';

  const loginSection = $('loginSection');
  const panelSection = $('panelSection');
  const loginForm = $('loginForm');
  const adminPassInput = $('adminPassInput');
  const loginError = $('loginError');
  const loginBtn = $('loginBtn');

  const stHostOnline = $('stHostOnline');
  const stMode = $('stMode');
  const stPower = $('stPower');
  const stViewers = $('stViewers');
  const stRoom = $('stRoom');

  const roomForm = $('roomForm');
  const newRoomInput = $('newRoomInput');
  const newPinInput = $('newPinInput');
  const kickViewersCheck = $('kickViewersCheck');
  const roomMsg = $('roomMsg');

  const adminPassForm = $('adminPassForm');
  const curAdminPass = $('curAdminPass');
  const nextAdminPass = $('nextAdminPass');
  const passMsg = $('passMsg');

  const refreshBtn = $('refreshBtn');
  const logoutBtn = $('logoutBtn');

  let token = localStorage.getItem(TOKEN_KEY) || '';
  let pollTimer = null;

  function showMsg(el, text, isErr) {
    el.textContent = text;
    el.className = isErr ? 'error-banner' : 'info-banner';
  }

  async function api(url, method = 'GET', body = null) {
    const headers = {};
    if (token) headers.Authorization = 'Bearer ' + token;
    if (body) headers['Content-Type'] = 'application/json';
    const resp = await fetch(url, {
      method,
      headers,
      body: body ? JSON.stringify(body) : undefined
    });
    const data = await resp.json().catch(() => ({}));
    if (resp.status === 401) {
      logout(true);
      throw new Error(data.error || 'Phiên đăng nhập hết hạn.');
    }
    if (!resp.ok || !data.ok) {
      throw new Error(data.error || `Lỗi HTTP ${resp.status}`);
    }
    return data;
  }

  async function refreshStatus(fillRoom) {
    try {
      const data = await api('/api/admin/status');
      const st = data.stats || {};
      const hs = data.hostState || {};

      stRoom.textContent = data.roomId || '--';
      if (fillRoom && !newRoomInput.value) {
        newRoomInput.value = data.roomId || '';
      }

      stHostOnline.textContent = st.hostOnline ? 'Đang trực tuyến' : 'Ngoại tuyến';
      stHostOnline.style.color = st.hostOnline ? '#8fd3a8' : '#d47068';

      if (!st.hostOnline) {
        stMode.textContent = 'Đã tắt dịch vụ';
      } else if (st.hostStandby) {
        stMode.textContent = 'Ngủ đông (chờ lệnh, tắt toàn bộ cam/mic/loa)';
      } else {
        const active = [];
        if (hs.cameraEnabled) active.push('Cam');
        if (hs.micEnabled) active.push('Mic');
        if (hs.audioPlaybackEnabled) active.push('Loa');
        stMode.textContent = 'Đang chạy: ' + (active.join(' + ') || 'Kết nối');
      }

      if (typeof hs.battery === 'number' && hs.battery >= 0) {
        const pct = Math.round(hs.battery * 100) + '%';
        const chg = hs.charging ? ' (Sạc)' : '';
        stPower.textContent = `${pct}${chg} · ${hs.thermal || '--'}`;
      } else {
        stPower.textContent = '--';
      }

      stViewers.textContent = String(st.viewersCount || 0);
    } catch (err) {
      if (token) {
        showMsg(roomMsg, err.message, true);
      }
    }
  }

  function showPanel() {
    loginSection.classList.add('hidden');
    panelSection.classList.remove('hidden');
    refreshStatus(true);
    clearInterval(pollTimer);
    pollTimer = setInterval(() => refreshStatus(false), 5000);
  }

  function logout(expired = false) {
    clearInterval(pollTimer);
    pollTimer = null;
    token = '';
    localStorage.removeItem(TOKEN_KEY);
    panelSection.classList.add('hidden');
    loginSection.classList.remove('hidden');
    if (expired) {
      loginError.textContent = 'Phiên Admin đã hết hạn, vui lòng đăng nhập lại.';
      loginError.classList.remove('hidden');
    }
  }

  loginForm.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    loginError.classList.add('hidden');
    loginBtn.disabled = true;
    try {
      const resp = await fetch('/api/admin/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ password: adminPassInput.value })
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || !data.ok) {
        throw new Error(data.error || 'Đăng nhập thất bại.');
      }
      token = data.token;
      localStorage.setItem(TOKEN_KEY, token);
      adminPassInput.value = '';
      showPanel();
    } catch (err) {
      loginError.textContent = err.message;
      loginError.classList.remove('hidden');
    } finally {
      loginBtn.disabled = false;
    }
  });

  roomForm.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    roomMsg.classList.add('hidden');
    try {
      const data = await api('/api/admin/room-credentials', 'POST', {
        roomId: newRoomInput.value.trim(),
        pin: newPinInput.value.trim(),
        disconnectViewers: kickViewersCheck.checked
      });
      newPinInput.value = '';
      showMsg(roomMsg, `Đã cập nhật phòng "${data.roomId}". Đã ngắt ${data.kickedViewers || 0} kết nối xem cũ.`, false);
      refreshStatus(false);
    } catch (err) {
      showMsg(roomMsg, err.message, true);
    }
  });

  adminPassForm.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    passMsg.classList.add('hidden');
    try {
      await api('/api/admin/password', 'POST', {
        currentPassword: curAdminPass.value,
        newPassword: nextAdminPass.value
      });
      curAdminPass.value = '';
      nextAdminPass.value = '';
      showMsg(passMsg, 'Đã đổi mật khẩu Admin thành công.', false);
    } catch (err) {
      showMsg(passMsg, err.message, true);
    }
  });

  refreshBtn.addEventListener('click', () => refreshStatus(false));
  logoutBtn.addEventListener('click', () => logout(false));

  if (token) {
    showPanel();
  }
})();
