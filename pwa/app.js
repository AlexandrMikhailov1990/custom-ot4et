'use strict';
/* DJI Live Bridge — веб-версия (PWA).
   Возможности браузера: камера телефона (getUserMedia), эфир по WebRTC (WHIP)
   на сервер-посредник, запись в файл, объединённый чат (Twitch/YouTube/VK/свой)
   с озвучкой. Прямой RTMP и DJI по Bluetooth в браузере недоступны — см. README. */

const $ = (sel) => document.querySelector(sel);
const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));

/* ---------------- Настройки (localStorage) ---------------- */

const LS_KEY = 'djilb.pwa.settings.v1';
const DEFAULT_SETTINGS = {
  twitchChannel: '',
  twitchToken: '',
  youtubeApiKey: '',
  youtubeLiveChatId: '',
  vkSlug: '',
  customChatUrl: '',
  whipUrl: '',
  captureHeight: '1080',
  preset: 'balanced',
  ttsEnabled: true,
  demoChat: false,
  chatPlatforms: { twitch: true, youtube: true, vk: true, custom: false }
};

function loadSettings() {
  try {
    const raw = localStorage.getItem(LS_KEY);
    if (!raw) return { ...DEFAULT_SETTINGS, chatPlatforms: { ...DEFAULT_SETTINGS.chatPlatforms } };
    const parsed = JSON.parse(raw);
    return {
      ...DEFAULT_SETTINGS,
      ...parsed,
      chatPlatforms: { ...DEFAULT_SETTINGS.chatPlatforms, ...(parsed.chatPlatforms || {}) }
    };
  } catch (_) {
    return { ...DEFAULT_SETTINGS, chatPlatforms: { ...DEFAULT_SETTINGS.chatPlatforms } };
  }
}

let S = loadSettings();
function saveSettings() {
  try { localStorage.setItem(LS_KEY, JSON.stringify(S)); } catch (_) { /* приватный режим */ }
}

const PRESET_BITRATE = { economy: 2_500_000, balanced: 4_500_000, maximum: 6_000_000 };

/* ---------------- Статус в шапке ---------------- */

const statusDot = $('#statusDot');
const statusText = $('#statusText');
function setStatus(text, mode) {
  statusText.textContent = text;
  statusDot.className = 'status-dot' + (mode ? ' ' + mode : '');
}

/* ---------------- Экраны (вкладки) ---------------- */

document.querySelectorAll('.bottom-nav button').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.bottom-nav button').forEach((b) => b.classList.toggle('active', b === btn));
    document.querySelectorAll('.screen').forEach((s) => s.classList.toggle('active', s.id === 'screen-' + btn.dataset.screen));
  });
});

/* ---------------- Камера ---------------- */

const videoEl = $('#preview');
const previewWrap = $('#previewWrap');
const btnCamera = $('#btnCamera');
const btnFlip = $('#btnFlip');
const btnGoLive = $('#btnGoLive');
const btnRecord = $('#btnRecord');
const liveErrorEl = $('#liveError');
const camStatsEl = $('#camStats');
const selResolution = $('#selResolution');
const selPreset = $('#selPreset');
const whipUrlInput = $('#whipUrl');

let camStream = null;
let facingMode = 'environment';
let whipPc = null;
let whipVideoSender = null;
let whipStatsTimer = null;
let lastStatsBytes = 0;
let lastStatsAt = 0;
let recorder = null;
let recorderChunks = [];
let recorderStartedAt = 0;
let recorderTimer = null;

function isLiveNow() { return whipPc !== null || recorder !== null; }
function liveError(message) { liveErrorEl.textContent = message || ''; }

function currentVideoConstraints() {
  const h = selResolution.value === '720' ? 720 : 1080;
  const w = h === 720 ? 1280 : 1920;
  return {
    width: { ideal: w },
    height: { ideal: h },
    frameRate: { ideal: 30 },
    facingMode: { ideal: facingMode }
  };
}

async function acquireStream() {
  const video = currentVideoConstraints();
  try {
    return await navigator.mediaDevices.getUserMedia({
      video,
      audio: { echoCancellation: true, noiseSuppression: true }
    });
  } catch (firstError) {
    // Микрофон запрещён отдельно — пробуем только видео.
    try {
      return await navigator.mediaDevices.getUserMedia({ video, audio: false });
    } catch (_) {
      throw firstError;
    }
  }
}

function updateCameraUI() {
  const on = camStream !== null;
  previewWrap.classList.toggle('cam-on', on);
  btnCamera.textContent = on ? '⏹ Выключить камеру' : '📷 Включить камеру';
  btnFlip.disabled = !on;
  btnGoLive.disabled = !on;
  btnRecord.disabled = !on;
  if (!on) camStatsEl.textContent = '';
}

function refreshCamStats(extra) {
  if (!camStream) return;
  const track = camStream.getVideoTracks()[0];
  const settings = track ? track.getSettings() : {};
  const parts = [];
  if (settings.width && settings.height) parts.push(`<strong>${settings.width}×${settings.height}</strong>`);
  if (settings.frameRate) parts.push(`@ ${Math.round(settings.frameRate)} fps`);
  if (extra) parts.push(extra);
  camStatsEl.innerHTML = parts.join(' ');
}

async function startCamera() {
  liveError('');
  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
    liveError('Браузер не поддерживает доступ к камере (нужен HTTPS и современный Safari/Chrome).');
    return;
  }
  try {
    camStream = await acquireStream();
    videoEl.srcObject = camStream;
    await videoEl.play().catch(() => {});
    updateCameraUI();
    refreshCamStats();
    setStatus('Камера включена', 'ready');
  } catch (e) {
    liveError('Не удалось включить камеру: ' + (e && e.name ? e.name : e) + '. Проверьте разрешения браузера для этого сайта.');
  }
}

async function stopCamera() {
  await disconnectWhip();
  if (recorder && recorder.state !== 'inactive') stopRecording();
  if (camStream) {
    camStream.getTracks().forEach((t) => t.stop());
    camStream = null;
  }
  videoEl.srcObject = null;
  updateCameraUI();
  setStatus('Готово', '');
}

btnCamera.addEventListener('click', async () => {
  if (camStream) await stopCamera();
  else await startCamera();
});

btnFlip.addEventListener('click', async () => {
  if (!camStream) return;
  facingMode = facingMode === 'user' ? 'environment' : 'user';
  liveError('');
  try {
    const newStream = await acquireStream();
    const newTrack = newStream.getVideoTracks()[0];
    const oldTracks = camStream.getTracks().slice();
    camStream = newStream;
    videoEl.srcObject = camStream;
    await videoEl.play().catch(() => {});
    if (whipVideoSender && newTrack) {
      try { await whipVideoSender.replaceTrack(newTrack); } catch (_) { /* останется старый трек до переподключения */ }
    }
    if (recorder && recorder.state !== 'inactive') {
      // Recorder привязан к старому потоку — аккуратно завершаем запись.
      stopRecording();
      liveError('Запись остановлена из-за смены камеры и сохранена в файл.');
    }
    oldTracks.forEach((t) => t.stop());
    refreshCamStats();
  } catch (e) {
    liveError('Не удалось переключить камеру: ' + (e && e.name ? e.name : e));
  }
});

selResolution.addEventListener('change', async () => {
  S.captureHeight = selResolution.value;
  saveSettings();
  if (camStream) {
    await stopCamera();
    await startCamera();
  }
});

/* ---------------- Эфир по WHIP (WebRTC) ---------------- */

async function connectWhip() {
  liveError('');
  const url = (whipUrlInput.value || '').trim();
  if (!url) {
    liveError('Укажите адрес WHIP-сервера (поле выше) или используйте запись в файл.');
    whipUrlInput.focus();
    return;
  }
  if (!camStream) return;
  setStatus('Подключение эфира…', '');

  const pc = new RTCPeerConnection();
  whipPc = pc;
  camStream.getTracks().forEach((track) => {
    const sender = pc.addTrack(track, camStream);
    if (track.kind === 'video') whipVideoSender = sender;
  });
  applyPresetBitrate();

  pc.onconnectionstatechange = () => {
    if (pc.connectionState === 'connected') {
      setStatus('В эфире', 'live');
      btnGoLive.textContent = '⏹ Остановить эфир';
      btnGoLive.classList.add('on');
      startStatsPolling(pc);
    } else if (pc.connectionState === 'disconnected' || pc.connectionState === 'failed' || pc.connectionState === 'closed') {
      if (whipPc === pc) disconnectWhip();
      liveError('Соединение эфира потеряно.');
    }
  };

  try {
    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    const resp = await fetch(url, {
      method: 'POST',
      headers: { 'Content-Type': 'application/sdp' },
      body: pc.localDescription.sdp
    });
    if (resp.status !== 201 && resp.status !== 200) {
      throw new Error('Сервер ответил HTTP ' + resp.status);
    }
    const answerSdp = await resp.text();
    await pc.setRemoteDescription({ type: 'answer', sdp: answerSdp });
  } catch (e) {
    await disconnectWhip();
    liveError('Не удалось начать эфир: ' + (e && e.message ? e.message : e));
    setStatus(camStream ? 'Камера включена' : 'Готово', camStream ? 'ready' : '');
  }
}

async function disconnectWhip() {
  if (whipStatsTimer) { clearInterval(whipStatsTimer); whipStatsTimer = null; }
  if (whipPc) {
    try { whipPc.close(); } catch (_) {}
    whipPc = null;
    whipVideoSender = null;
  }
  btnGoLive.textContent = '🔴 В эфир';
  btnGoLive.classList.remove('on');
  refreshCamStats();
  if (camStream && !recorder) setStatus('Камера включена', 'ready');
}

function applyPresetBitrate() {
  if (!whipVideoSender) return;
  try {
    const params = whipVideoSender.getParameters();
    if (!params.encodings || params.encodings.length === 0) params.encodings = [{}];
    params.encodings[0].maxBitrate = PRESET_BITRATE[selPreset.value] || PRESET_BITRATE.balanced;
    whipVideoSender.setParameters(params).catch(() => {});
  } catch (_) { /* старый Safari может не поддерживать */ }
}

function startStatsPolling(pc) {
  lastStatsBytes = 0;
  lastStatsAt = Date.now();
  if (whipStatsTimer) clearInterval(whipStatsTimer);
  whipStatsTimer = setInterval(async () => {
    if (whipPc !== pc) return;
    try {
      const stats = await pc.getStats();
      let bytes = 0;
      stats.forEach((report) => {
        if (report.type === 'outbound-rtp' && report.kind === 'video') bytes += report.bytesSent || 0;
      });
      const now = Date.now();
      if (lastStatsAt > 0 && bytes >= lastStatsBytes) {
        const bps = ((bytes - lastStatsBytes) * 8) / Math.max(1, (now - lastStatsAt) / 1000);
        refreshCamStats(`• битрейт <strong>${(bps / 1_000_000).toFixed(1)} Мбит/с</strong>`);
      }
      lastStatsBytes = bytes;
      lastStatsAt = now;
    } catch (_) { /* статистика необязательна */ }
  }, 1000);
}

selPreset.addEventListener('change', () => {
  S.preset = selPreset.value;
  saveSettings();
  applyPresetBitrate();
});

btnGoLive.addEventListener('click', async () => {
  if (whipPc) {
    await disconnectWhip();
    setStatus(camStream ? 'Камера включена' : 'Готово', camStream ? 'ready' : '');
  } else {
    await connectWhip();
  }
});

/* ---------------- Запись в файл ---------------- */

function pickRecorderMime() {
  if (typeof MediaRecorder === 'undefined') return null;
  const candidates = [
    'video/mp4;codecs=avc1.640028,mp4a.40.2',
    'video/mp4',
    'video/webm;codecs=vp9,opus',
    'video/webm'
  ];
  return candidates.find((m) => { try { return MediaRecorder.isTypeSupported(m); } catch (_) { return false; } }) || '';
}

function startRecording() {
  if (!camStream) return;
  const mime = pickRecorderMime();
  if (mime === null) {
    liveError('Этот браузер не умеет записывать видео (MediaRecorder недоступен).');
    return;
  }
  try {
    recorderChunks = [];
    recorder = new MediaRecorder(camStream, mime ? { mimeType: mime, videoBitsPerSecond: PRESET_BITRATE[selPreset.value] || PRESET_BITRATE.balanced } : undefined);
  } catch (e) {
    liveError('Не удалось начать запись: ' + (e && e.message ? e.message : e));
    return;
  }
  recorder.ondataavailable = (event) => { if (event.data && event.data.size > 0) recorderChunks.push(event.data); };
  recorder.onstop = () => {
    const type = recorder.mimeType || mime || 'video/mp4';
    const blob = new Blob(recorderChunks, { type });
    recorderChunks = [];
    recorder = null;
    if (recorderTimer) { clearInterval(recorderTimer); recorderTimer = null; }
    btnRecord.textContent = '● Запись';
    btnRecord.classList.remove('on');
    if (!whipPc) setStatus(camStream ? 'Камера включена' : 'Готово', camStream ? 'ready' : '');
    else setStatus('В эфире', 'live');
    refreshCamStats();
    saveRecording(blob, type);
  };
  recorder.start(1000);
  recorderStartedAt = Date.now();
  btnRecord.textContent = '⏹ Стоп записи';
  btnRecord.classList.add('on');
  setStatus('Идёт запись', 'live');
  liveError('');
  recorderTimer = setInterval(() => {
    const sec = Math.floor((Date.now() - recorderStartedAt) / 1000);
    const mm = String(Math.floor(sec / 60)).padStart(2, '0');
    const ss = String(sec % 60).padStart(2, '0');
    camStatsEl.innerHTML = `● REC <strong>${mm}:${ss}</strong>`;
  }, 500);
}

function stopRecording() {
  if (recorder && recorder.state !== 'inactive') {
    try { recorder.stop(); } catch (_) {}
  }
}

async function saveRecording(blob, type) {
  if (!blob || blob.size === 0) return;
  const pad = (n) => String(n).padStart(2, '0');
  const d = new Date();
  const ext = type.includes('webm') ? 'webm' : 'mp4';
  const name = `livebridge-${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}.${ext}`;
  try {
    const file = new File([blob], name, { type });
    if (navigator.canShare && navigator.canShare({ files: [file] })) {
      await navigator.share({ files: [file], title: 'Запись эфира' });
      return;
    }
  } catch (_) { /* пользователь мог отменить шаринг — пробуем скачивание */ }
  const a = document.createElement('a');
  const url = URL.createObjectURL(blob);
  a.href = url;
  a.download = name;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 5000);
  liveError('Запись сохранена файлом «' + name + '».');
}

btnRecord.addEventListener('click', () => {
  if (recorder && recorder.state !== 'inactive') stopRecording();
  else startRecording();
});

/* ---------------- Озвучка (TTS) ---------------- */

const announcer = {
  queue: [],
  speaking: false,
  pickVoice() {
    try {
      const voices = speechSynthesis.getVoices();
      return voices.find((v) => (v.lang || '').toLowerCase().startsWith('ru'))
        || voices.find((v) => v.default) || null;
    } catch (_) { return null; }
  },
  say(text, priority) {
    if (!S.ttsEnabled || !text) return;
    try {
      const utterance = new SpeechSynthesisUtterance(text);
      utterance.lang = 'ru-RU';
      const voice = this.pickVoice();
      if (voice) utterance.voice = voice;
      utterance.rate = 1.0;
      if (priority) {
        this.queue.unshift(utterance);
      } else {
        if (this.queue.length >= 20) this.queue.shift();
        this.queue.push(utterance);
      }
      this.pump();
    } catch (_) { /* TTS недоступен — молча пропускаем */ }
  },
  pump() {
    if (this.speaking || this.queue.length === 0) return;
    const utterance = this.queue.shift();
    this.speaking = true;
    const done = () => { this.speaking = false; this.pump(); };
    utterance.onend = done;
    utterance.onerror = done;
    try { speechSynthesis.speak(utterance); } catch (_) { done(); }
  },
  stop() {
    this.queue = [];
    try { speechSynthesis.cancel(); } catch (_) {}
    this.speaking = false;
  }
};

function speechTextFor(msg) {
  if (!msg || msg.kind === 'system') return null;
  let text = (msg.text || '').trim();
  if (!text) return null;
  if (text.startsWith('/')) return null; // команды чата не озвучиваем
  text = text.replace(/https?:\/\/\S+/g, 'ссылка');
  if (text.length > 280) text = text.slice(0, 280);
  if (msg.kind === 'donation') {
    const amount = msg.amount ? `, ${msg.amount}` : '';
    return `${msg.author} прислал донат${amount}. ${text}`;
  }
  return `${msg.author}: ${text}`;
}

function maybeAnnounce(msg) {
  if (!S.ttsEnabled) return;
  // Как и в нативном приложении: озвучка сообщений — пока идёт эфир/запись
  // (или включён демо-чат для проверки без реального стрима).
  if (!isLiveNow() && !S.demoChat) return;
  const text = speechTextFor(msg);
  if (text) announcer.say(text, msg.kind === 'donation');
}

/* ---------------- Единый чат: лента ---------------- */

const PLATFORM_META = {
  twitch: { label: 'Twitch', color: 'var(--twitch)' },
  youtube: { label: 'YouTube', color: 'var(--youtube)' },
  vk: { label: 'VK', color: 'var(--vk)' },
  custom: { label: 'Свой', color: '#8a94a6' },
  demo: { label: 'Демо', color: 'var(--amber)' }
};

const chatFeed = $('#chatFeed');
const chatEmpty = $('#chatEmpty');
const seenIds = new Set();
const MAX_CHAT_NODES = 400;

function addChatMessage(msg) {
  if (!msg) return;
  const dedupeKey = msg.platform + ':' + (msg.providerId || (msg.author + '|' + msg.text + '|' + msg.at));
  if (msg.providerId) {
    if (seenIds.has(dedupeKey)) return;
    seenIds.add(dedupeKey);
    if (seenIds.size > 4000) seenIds.clear();
  }
  if (chatEmpty) chatEmpty.remove();

  const row = document.createElement('div');
  row.className = 'chat-msg' + (msg.kind === 'donation' ? ' donation' : '') + (msg.kind === 'system' ? ' system' : '');

  const meta = PLATFORM_META[msg.platform] || PLATFORM_META.custom;
  const badge = document.createElement('span');
  badge.className = 'badge';
  badge.style.background = meta.color;
  badge.textContent = meta.label;
  row.appendChild(badge);

  if (msg.kind !== 'system') {
    const author = document.createElement('span');
    author.className = 'author';
    author.textContent = msg.author || '—';
    row.appendChild(author);
  }

  const body = document.createElement('span');
  let text = msg.text || '';
  if (msg.kind === 'donation' && msg.amount) text = `[${msg.amount}] ${text}`;
  body.textContent = text;
  row.appendChild(body);

  chatFeed.appendChild(row);
  while (chatFeed.children.length > MAX_CHAT_NODES) chatFeed.firstChild.remove();
  const nearBottom = chatFeed.scrollHeight - chatFeed.scrollTop - chatFeed.clientHeight < 120;
  if (nearBottom) chatFeed.scrollTop = chatFeed.scrollHeight;

  maybeAnnounce(msg);
}

function addSystemMessage(platform, text) {
  addChatMessage({ platform, kind: 'system', author: '', text, at: Date.now() });
}

/* ---------------- Провайдеры чата ---------------- */

const providerStatusesEl = $('#providerStatuses');
function setProviderStatus(name, text) {
  let el = document.getElementById('status-' + name);
  if (!el) {
    el = document.createElement('div');
    el.className = 'provider-status';
    el.id = 'status-' + name;
    providerStatusesEl.appendChild(el);
  }
  el.textContent = text;
}

let activeProviders = [];

function stopAllProviders() {
  activeProviders.forEach((p) => { try { p.stop(); } catch (_) {} });
  activeProviders = [];
  providerStatusesEl.innerHTML = '';
}

/* --- Twitch: IRC по WebSocket (чтение анонимно, запись — с OAuth-токеном) --- */

function unescapeTwitchTag(value) {
  return value.replace(/\\s/g, ' ').replace(/\\n/g, '\n').replace(/\\\\/g, '\\').replace(/\\:/g, ':').replace(/\\r/g, '');
}

function parseTwitchLine(line) {
  let tags = {};
  let rest = line;
  if (rest.startsWith('@')) {
    const sp = rest.indexOf(' ');
    if (sp < 0) return null;
    rest.slice(1, sp).split(';').forEach((kv) => {
      const eq = kv.indexOf('=');
      if (eq > 0) tags[kv.slice(0, eq)] = unescapeTwitchTag(kv.slice(eq + 1));
    });
    rest = rest.slice(sp + 1);
  }
  let prefix = '';
  if (rest.startsWith(':')) {
    const sp = rest.indexOf(' ');
    if (sp < 0) return null;
    prefix = rest.slice(1, sp);
    rest = rest.slice(sp + 1);
  }
  const sp = rest.indexOf(' ');
  const command = sp < 0 ? rest : rest.slice(0, sp);
  let params = sp < 0 ? '' : rest.slice(sp + 1);
  let trailing = '';
  const ti = params.indexOf(' :');
  if (ti >= 0) { trailing = params.slice(ti + 2); params = params.slice(0, ti); }
  const nick = (prefix.split('!')[0] || '').toLowerCase();
  const author = tags['display-name'] || nick || '—';

  if (command === 'PING') return { ping: trailing || params };
  if (command === 'PRIVMSG') {
    return { platform: 'twitch', kind: 'chat', providerId: tags.id || '', author, text: trailing, at: Date.now() };
  }
  if (command === 'USERNOTICE') {
    const msgId = tags['msg-id'] || '';
    const isRaid = msgId.includes('raid');
    const isSub = msgId.includes('sub') || msgId.includes('gift');
    const announce = tags['system-msg'] || (isRaid ? 'рейд!' : isSub ? 'подписка!' : 'событие канала');
    return {
      platform: 'twitch',
      kind: isRaid || isSub ? 'donation' : 'system',
      providerId: tags.id || '',
      author,
      text: trailing || announce,
      at: Date.now()
    };
  }
  if (command === 'CLEARCHAT') {
    return { platform: 'twitch', kind: 'system', author: '', text: 'Чат очищен модератором.', at: Date.now() };
  }
  return null;
}

function startTwitchProvider() {
  const channel = (S.twitchChannel || '').trim().replace(/^#/, '').toLowerCase();
  if (!channel) return null;
  const token = (S.twitchToken || '').trim().replace(/^oauth:/i, '');
  let ws = null;
  let stopped = false;
  let retryDelay = 1000;
  let reconnectTimer = null;

  const provider = {
    send(text) {
      if (ws && ws.readyState === WebSocket.OPEN && token) {
        ws.send(`PRIVMSG #${channel} :${text}`);
        return true;
      }
      return false;
    },
    stop() {
      stopped = true;
      if (reconnectTimer) clearTimeout(reconnectTimer);
      if (ws) { try { ws.close(); } catch (_) {} ws = null; }
    }
  };

  function connect() {
    if (stopped) return;
    ws = new WebSocket('wss://irc-ws.chat.twitch.tv:443');
    ws.onopen = () => {
      retryDelay = 1000;
      if (token) {
        ws.send('PASS oauth:' + token);
        ws.send('NICK ' + channel);
      } else {
        ws.send('PASS SCHMOOPIIE');
        ws.send('NICK justinfan' + Math.floor(Math.random() * 90000 + 10000));
      }
      ws.send('CAP REQ :twitch.tv/tags twitch.tv/commands');
      ws.send('JOIN #' + channel);
      setProviderStatus('twitch', `Twitch #${channel}: подключено${token ? ' (с отправкой)' : ''}.`);
    };
    ws.onmessage = (event) => {
      String(event.data).split('\r\n').forEach((rawLine) => {
        if (!rawLine) return;
        const parsed = parseTwitchLine(rawLine);
        if (!parsed) return;
        if (parsed.ping) { try { ws.send('PONG :' + parsed.ping); } catch (_) {} return; }
        addChatMessage(parsed);
      });
    };
    ws.onerror = () => setProviderStatus('twitch', `Twitch #${channel}: ошибка соединения, переподключение…`);
    ws.onclose = () => {
      ws = null;
      if (stopped) return;
      reconnectTimer = setTimeout(connect, retryDelay);
      retryDelay = Math.min(15000, retryDelay * 2);
    };
  }

  connect();
  return provider;
}

/* --- YouTube: опрос официального Data API --- */

function startYouTubeProvider() {
  const apiKey = (S.youtubeApiKey || '').trim();
  const liveChatId = (S.youtubeLiveChatId || '').trim();
  if (!apiKey || !liveChatId) return null;
  let stopped = false;
  let timer = null;
  let pageToken = '';

  async function pollOnce() {
    if (stopped) return;
    try {
      let url = `https://www.googleapis.com/youtube/v3/liveChat/messages?part=snippet,authorDetails&liveChatId=${encodeURIComponent(liveChatId)}&key=${encodeURIComponent(apiKey)}`;
      if (pageToken) url += '&pageToken=' + encodeURIComponent(pageToken);
      const resp = await fetch(url);
      if (!resp.ok) throw new Error('HTTP ' + resp.status);
      const json = await resp.json();
      pageToken = json.nextPageToken || '';
      const items = Array.isArray(json.items) ? json.items : [];
      items.forEach((item) => {
        const snippet = item.snippet || {};
        const details = snippet.textMessageDetails || {};
        let text = details.messageText || snippet.displayMessage || '';
        let kind = 'chat';
        let amount = null;
        if (snippet.superChatDetails) {
          kind = 'donation';
          const micros = parseInt(snippet.superChatDetails.amountMicros || '0', 10);
          amount = `${(micros / 1e6).toFixed(2)} ${snippet.superChatDetails.currency || ''}`.trim();
        }
        addChatMessage({
          platform: 'youtube',
          kind,
          providerId: item.id || '',
          author: (item.authorDetails && item.authorDetails.displayName) || '—',
          text,
          amount,
          at: Date.now()
        });
      });
      const interval = clamp((json.pollingIntervalMillis || 5000) / 1000, 1.5, 30) * 1000;
      setProviderStatus('youtube', `YouTube: опрос каждые ${(interval / 1000).toFixed(1)} с.`);
      timer = setTimeout(pollOnce, interval);
    } catch (e) {
      setProviderStatus('youtube', 'YouTube: ' + (e && e.message ? e.message : e) + ' — повтор через 10 с.');
      timer = setTimeout(pollOnce, 10000);
    }
  }

  pollOnce();
  return { stop() { stopped = true; if (timer) clearTimeout(timer); } };
}

/* --- Универсальный опрос JSON (VK и свой сервер) --- */

function extractItems(json) {
  if (Array.isArray(json)) return json;
  if (json && Array.isArray(json.messages)) return json.messages;
  if (json && Array.isArray(json.items)) return json.items;
  if (json && Array.isArray(json.data)) return json.data;
  if (json && Array.isArray(json.results)) return json.results;
  return [];
}

function genericItemToMessage(platform, it, index, backlogFlag) {
  if (!it || typeof it !== 'object') return null;
  const text = it.text ?? it.message ?? it.content ?? it.body ?? '';
  if (!text) return null;
  let author = it.author;
  if (author && typeof author === 'object') author = author.name || author.login || author.username;
  if (!author) author = it.name || it.user_name || it.username || it.displayName || '—';
  let amount = null;
  const rawAmount = it.amount ?? it.amountMicros ?? it.donationAmount;
  if (rawAmount != null) {
    const num = typeof rawAmount === 'string' ? parseFloat(rawAmount) : rawAmount;
    amount = typeof num === 'number' && rawAmount > 9000 ? `${(num / 1e6).toFixed(2)}` : String(rawAmount);
  }
  return {
    platform,
    kind: amount ? 'donation' : 'chat',
    providerId: String(it.id ?? it.message_id ?? it.msg_id ?? `${platform}-${index}`),
    author: String(author),
    text: String(text),
    amount,
    at: Date.now(),
    backlog: backlogFlag
  };
}

function startPollingProvider(name, platform, url, label) {
  if (!url) return null;
  let stopped = false;
  let timer = null;
  let firstBatch = true;
  const seen = new Set();

  async function pollOnce() {
    if (stopped) return;
    try {
      const resp = await fetch(url);
      if (!resp.ok) throw new Error('HTTP ' + resp.status);
      const json = await resp.json();
      const items = extractItems(json);
      items.forEach((it, idx) => {
        const msg = genericItemToMessage(platform, it, idx, firstBatch);
        if (!msg) return;
        const key = platform + ':' + msg.providerId;
        if (seen.has(key)) return;
        seen.add(key);
        if (!firstBatch) addChatMessage(msg);
        else {
          // Первый (исторический) батч показываем, но не озвучиваем.
          const speakWas = S.ttsEnabled;
          S.ttsEnabled = false;
          addChatMessage(msg);
          S.ttsEnabled = speakWas;
        }
      });
      firstBatch = false;
      setProviderStatus(name, `${label}: опрос работает, сообщений: ${items.length}.`);
      timer = setTimeout(pollOnce, 3000);
    } catch (e) {
      setProviderStatus(name, `${label}: ${e && e.message ? e.message : e} — повтор через 10 с.`);
      timer = setTimeout(pollOnce, 10000);
    }
  }

  pollOnce();
  return { stop() { stopped = true; if (timer) clearTimeout(timer); } };
}

/* --- Демо-чат для проверки без реальных ключей --- */

const DEMO_AUTHORS = ['Аня', 'Миша', 'Кот_Барсик', 'Оля', 'DmitryK', 'Ведущий', 'Гость_77', 'Настя'];
const DEMO_TEXTS = [
  'Привет всем! Отличный стрим 🔥',
  'Звук и картинка супер, спасибо!',
  'А камера у тебя какая?',
  'Привет из Варшавы 👋',
  'Когда следующий эфир?',
  'Хаха, это лучшее 😂',
  'Сделай погромче голос, пожалуйста',
  'Вопрос: что за микрофон?',
  'Всем хорошего вечера!',
  'Проверяю, долетают ли сообщения в чат'
];

function startDemoProvider() {
  let stopped = false;
  let timer = null;
  let counter = 0;
  function emit() {
    if (stopped) return;
    counter += 1;
    const isDonation = counter % 8 === 0;
    addChatMessage({
      platform: 'demo',
      kind: isDonation ? 'donation' : 'chat',
      providerId: 'demo-' + counter + '-' + Date.now(),
      author: DEMO_AUTHORS[Math.floor(Math.random() * DEMO_AUTHORS.length)],
      text: isDonation ? 'Спасибо за стрим, так держать!' : DEMO_TEXTS[Math.floor(Math.random() * DEMO_TEXTS.length)],
      amount: isDonation ? '100 ₽' : null,
      at: Date.now()
    });
    timer = setTimeout(emit, 3000 + Math.random() * 4000);
  }
  setProviderStatus('demo', 'Демо-чат включён: сообщения генерируются локально.');
  timer = setTimeout(emit, 800);
  return { stop() { stopped = true; if (timer) clearTimeout(timer); } };
}

/* --- Запуск/перезапуск всех провайдеров по настройкам --- */

function restartChatProviders() {
  stopAllProviders();
  if (S.chatPlatforms.twitch && S.twitchChannel) {
    const p = startTwitchProvider();
    if (p) activeProviders.push(p);
  }
  if (S.chatPlatforms.youtube && S.youtubeApiKey && S.youtubeLiveChatId) {
    const p = startYouTubeProvider();
    if (p) activeProviders.push(p);
  }
  if (S.chatPlatforms.vk && S.vkSlug) {
    const slug = S.vkSlug.trim().replace(/^.*vkvideo\.ru\//, '').split('/')[0];
    const p = startPollingProvider('vk', 'vk', `https://api.live.vkvideo.ru/v1/blog/${encodeURIComponent(slug)}/public_video_stream/chat`, 'VK');
    if (p) activeProviders.push(p);
  }
  if (S.chatPlatforms.custom && S.customChatUrl) {
    const p = startPollingProvider('custom', 'custom', S.customChatUrl.trim(), 'Свой сервер');
    if (p) activeProviders.push(p);
  }
  if (S.demoChat) {
    const p = startDemoProvider();
    if (p) activeProviders.push(p);
  }
}

let chatRestartTimer = null;
function scheduleChatRestart() {
  if (chatRestartTimer) clearTimeout(chatRestartTimer);
  chatRestartTimer = setTimeout(restartChatProviders, 700);
}

/* ---------------- Привязка полей настроек ---------------- */

function bindTextField(id, key, onChange) {
  const el = $(id);
  if (!el) return;
  el.value = S[key] || '';
  el.addEventListener('input', () => {
    S[key] = el.value;
    saveSettings();
    if (onChange) onChange();
  });
}

function bindChatToggle(id, platformKey) {
  const el = $(id);
  if (!el) return;
  el.checked = !!S.chatPlatforms[platformKey];
  el.addEventListener('change', () => {
    S.chatPlatforms[platformKey] = el.checked;
    saveSettings();
    restartChatProviders();
    if (platformKey === 'custom' && el.checked && !S.customChatUrl) {
      document.querySelector('[data-screen="settings"]').click();
    }
  });
}

selResolution.value = S.captureHeight === '720' ? '720' : '1080';
selPreset.value = ['economy', 'balanced', 'maximum'].includes(S.preset) ? S.preset : 'balanced';
whipUrlInput.value = S.whipUrl || '';
whipUrlInput.addEventListener('input', () => { S.whipUrl = whipUrlInput.value; saveSettings(); });

bindTextField('#twitchChannel', 'twitchChannel', scheduleChatRestart);
bindTextField('#twitchToken', 'twitchToken', scheduleChatRestart);
bindTextField('#youtubeApiKey', 'youtubeApiKey', scheduleChatRestart);
bindTextField('#youtubeLiveChatId', 'youtubeLiveChatId', scheduleChatRestart);
bindTextField('#vkSlug', 'vkSlug', scheduleChatRestart);
bindTextField('#customChatUrl', 'customChatUrl', scheduleChatRestart);

bindChatToggle('#tglTwitch', 'twitch');
bindChatToggle('#tglYouTube', 'youtube');
bindChatToggle('#tglVk', 'vk');
bindChatToggle('#tglCustom', 'custom');

const tglDemo = $('#tglDemo');
tglDemo.checked = !!S.demoChat;
tglDemo.addEventListener('change', () => {
  S.demoChat = tglDemo.checked;
  saveSettings();
  restartChatProviders();
});

const tglTts = $('#tglTts');
tglTts.checked = S.ttsEnabled !== false;
tglTts.addEventListener('change', () => {
  S.ttsEnabled = tglTts.checked;
  saveSettings();
  if (!S.ttsEnabled) announcer.stop();
});

$('#btnTtsStop').addEventListener('click', () => announcer.stop());

$('#btnResetSettings').addEventListener('click', () => {
  try { localStorage.removeItem(LS_KEY); } catch (_) {}
  location.reload();
});

/* ---------------- Отправка сообщений (Twitch с токеном) ---------------- */

const chatInput = $('#chatInput');
const sendResult = $('#sendResult');
function trySend() {
  const text = chatInput.value.trim();
  if (!text) return;
  const twitch = activeProviders.find((p) => typeof p.send === 'function');
  if (twitch && twitch.send(text)) {
    chatInput.value = '';
    sendResult.textContent = 'Сообщение отправлено в Twitch.';
  } else {
    sendResult.textContent = 'Отправка доступна только в Twitch и только с заданным OAuth-токеном (экран «Настройки»).';
  }
}
$('#btnSend').addEventListener('click', trySend);
chatInput.addEventListener('keydown', (e) => { if (e.key === 'Enter') trySend(); });

/* ---------------- Установка на экран «Домой» ---------------- */

const installBanner = $('#installBanner');
const btnInstall = $('#btnInstall');
const iosInstallHint = $('#iosInstallHint');
let deferredInstallPrompt = null;

function isStandalone() {
  return window.matchMedia('(display-mode: standalone)').matches || window.navigator.standalone === true;
}

window.addEventListener('beforeinstallprompt', (e) => {
  e.preventDefault();
  deferredInstallPrompt = e;
  if (!isStandalone()) {
    installBanner.hidden = false;
    btnInstall.hidden = false;
  }
});

btnInstall.addEventListener('click', async () => {
  if (!deferredInstallPrompt) return;
  deferredInstallPrompt.prompt();
  try { await deferredInstallPrompt.userChoice; } catch (_) {}
  deferredInstallPrompt = null;
  btnInstall.hidden = true;
});

(function initInstallHints() {
  if (isStandalone()) return;
  const ua = navigator.userAgent || '';
  const isIOS = /iphone|ipad|ipod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  if (isIOS) {
    installBanner.hidden = false;
    iosInstallHint.hidden = false;
  } else {
    installBanner.hidden = false;
    $('#installText').textContent = 'Эту страницу можно установить как приложение: в меню браузера выберите «Установить приложение» / «Добавить на главный экран».';
  }
})();

/* ---------------- Инициализация ---------------- */

updateCameraUI();
restartChatProviders();
setStatus('Готово', '');

if ('serviceWorker' in navigator) {
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('sw.js').catch(() => { /* офлайн-кэш необязателен */ });
  });
}

if (speechSynthesis && typeof speechSynthesis.onvoiceschanged !== 'undefined') {
  speechSynthesis.onvoiceschanged = () => { /* голоса подтянутся при следующей реплике */ };
}
