/* ============================================================
   «Топа и потерянная радуга» — interactive toddler cartoon
   Scenes, narration (RU speech synthesis), gentle music (WebAudio),
   tap-to-count interactions, song scene.
   ============================================================ */
(function () {
  'use strict';

  /* ---------- Scene script ---------- */
  var SCENES = [
    {
      title: 'Доброе утро',
      duration: 12500,
      caption: 'Доброе утро! Солнышко проснулось, <strong>Топа</strong> открыл глаза и улыбнулся.',
      say: 'Доброе утро! Солнышко проснулось. Птички запели: чик-чирик! Мишка Топа открыл глаза и улыбнулся.'
    },
    {
      title: 'Потерялась радуга',
      duration: 13500,
      caption: 'Радуга <strong>потеряла все цвета</strong>! Что делать? Зовём друзей!',
      say: 'Топа вышел на полянку и ахнул! Радуга потеряла все свои цвета! Что же делать? Надо позвать друзей на помощь!'
    },
    {
      title: 'Зайка Мила',
      duration: 20000, color: 'yellow', colorWord: 'ЖЁЛТЫЙ', colorBg: '#F4B400', taps: 3,
      hint: 'Нажимай на жёлтый шарик!',
      caption: 'Зайка <strong>Мила</strong> принесла жёлтый шарик! Нажимай и считай!',
      say: 'Прискакала зайка Мила. У неё шарик, жёлтый, как солнышко! Нажимай на шарик и считай: раз, два, три! Жёлтый!'
    },
    {
      title: 'Лисёнок Рыжик',
      duration: 20000, color: 'red', colorWord: 'КРАСНЫЙ', colorBg: '#FF3B30', taps: 3,
      hint: 'Нажимай на красный цветок!',
      caption: 'Лисёнок <strong>Рыжик</strong> несёт красный цветок! Нажимай и считай!',
      say: 'А вот лисёнок Рыжик! Он несёт красный цветок. Нажимай на цветок: раз, два, три! Красный!'
    },
    {
      title: 'Лягушонок Ква',
      duration: 20000, color: 'green', colorWord: 'ЗЕЛЁНЫЙ', colorBg: '#43A047', taps: 3,
      hint: 'Нажимай на зелёный листик!',
      caption: 'Дождик! Лягушонок <strong>Ква</strong> прячется под зелёный лист!',
      say: 'Кап-кап! Пошёл дождик. Лягушонок Ква прячется под зелёный листик. Нажимай на листик: раз, два, три! Зелёный!'
    },
    {
      title: 'Птичка Пи',
      duration: 19000, color: 'blue', colorWord: 'СИНИЙ', colorBg: '#2F80C9', taps: 3,
      hint: 'Нажимай на синее пёрышко!',
      caption: 'Птичка <strong>Пи</strong> принесла синий цвет, как небо!',
      say: 'С неба спустилась птичка Пи. Она принесла синий цвет, как небо! Нажимай на пёрышко: раз, два, три! Синий!'
    },
    {
      title: 'Ёжик Ёня',
      duration: 22500, color: 'purple', colorWord: 'ФИОЛЕТОВЫЙ', colorBg: '#9B5DE5', taps: 5,
      hint: 'Нажимай на цветочек и считай до пяти!',
      caption: 'Ёжик <strong>Ёня</strong> — фиолетовый! Считаем до пяти!',
      say: 'А ёжик Ёня несёт фиолетовый цветочек. Все друзья вместе! Нажимай и считай: один, два, три, четыре, пять! Ура!'
    },
    {
      title: 'Радуга возвращается!',
      duration: 16500,
      caption: 'Жёлтый, красный, зелёный, синий, фиолетовый — <strong>радуга вернулась!</strong>',
      say: 'Смотри! Цвета летят на небо: жёлтый, красный, зелёный, синий, фиолетовый! Радуга вернулась!'
    },
    {
      title: 'Песенка и танец',
      duration: 31000,
      caption: 'А теперь потанцуем! Пой песенку про радугу!',
      say: 'А теперь потанцуем! Пой песенку про радугу!'
    },
    {
      title: 'Пока-пока!',
      duration: 21000,
      caption: 'Какая красивая радуга! <strong>Пока-пока!</strong>',
      say: 'Какая красивая радуга! Спасибо, друзья! Пока-пока! До новых встреч!'
    }
  ];

  var COUNT_WORDS = ['РАЗ!', 'ДВА!', 'ТРИ!', 'ЧЕТЫРЕ!', 'ПЯТЬ!'];
  var COLOR_ORDER = ['yellow', 'red', 'green', 'blue', 'purple'];

  /* ---------- DOM ---------- */
  var stage = document.getElementById('stage');
  var scenesEls = Array.prototype.slice.call(document.querySelectorAll('.scene'));
  var captionText = document.getElementById('captionText');
  var colorWordEl = document.getElementById('colorWord');
  var hintPill = document.getElementById('hintPill');
  var countPop = document.getElementById('countPop');
  var progressFill = document.getElementById('progressFill');
  var titleScreen = document.getElementById('titleScreen');
  var playBtn = document.getElementById('playBtn');
  var playIcon = document.getElementById('playIcon');
  var playLabel = document.getElementById('playLabel');
  var prevBtn = document.getElementById('prevBtn');
  var nextBtn = document.getElementById('nextBtn');
  var voiceBtn = document.getElementById('voiceBtn');
  var musicBtn = document.getElementById('musicBtn');
  var fsBtn = document.getElementById('fsBtn');
  var bigPlayBtn = document.getElementById('bigPlayBtn');
  var replayBtn = document.getElementById('replayBtn');
  var chaptersEl = document.getElementById('chapters');
  var cdots = Array.prototype.slice.call(document.querySelectorAll('.cdot'));

  /* ---------- State ---------- */
  var current = 0;
  var started = false;
  var playing = false;
  var endsAt = 0;
  var remainingMs = SCENES[0].duration;
  var tapCount = 0;
  var tapDone = false;
  var lyricTimer = null;
  var voiceOn = true;
  var musicOn = true;

  /* ---------- Chapters ---------- */
  var chapterBtns = SCENES.map(function (cfg, i) {
    var b = document.createElement('button');
    b.type = 'button';
    b.className = 'chapter-btn';
    b.innerHTML = '<span class="num">' + (i + 1) + '</span>' + cfg.title;
    b.setAttribute('aria-label', 'Сцена ' + (i + 1) + '. ' + cfg.title);
    b.addEventListener('click', function () { jumpTo(i); });
    chaptersEl.appendChild(b);
    return b;
  });

  /* ---------- Voice (RU speech synthesis) ---------- */
  function pickVoice() {
    if (!('speechSynthesis' in window)) return null;
    var voices = window.speechSynthesis.getVoices();
    var ru = voices.filter(function (v) { return /^ru/i.test(v.lang); });
    if (!ru.length) return null;
    var nice = /anna|elena|irina|milena|tatiana|ekaterina|yandex|irina|oksana/i;
    for (var i = 0; i < ru.length; i++) if (nice.test(ru[i].name)) return ru[i];
    return ru[0];
  }
  if ('speechSynthesis' in window) {
    pickVoice();
    window.speechSynthesis.onvoiceschanged = pickVoice;
  }
  function speak(text) {
    if (!voiceOn || !('speechSynthesis' in window) || !text) return;
    try {
      window.speechSynthesis.cancel();
      var u = new SpeechSynthesisUtterance(text);
      u.lang = 'ru-RU'; u.rate = 0.94; u.pitch = 1.06; u.volume = 1;
      var v = pickVoice(); if (v) u.voice = v;
      window.speechSynthesis.speak(u);
    } catch (e) { /* voice is a bonus; film continues silently */ }
  }
  function stopVoice() {
    if ('speechSynthesis' in window) { try { window.speechSynthesis.cancel(); } catch (e) {} }
  }

  /* ---------- Music & sounds (WebAudio, original melody) ---------- */
  var audioCtx = null, musicTimer = null, musicStep = 0;
  var MELODY = [
    523.25, 587.33, 659.25, 783.99, 659.25, 783.99, 880.00, 783.99,
    659.25, 587.33, 523.25, 587.33, 659.25, 0, 587.33, 0,
    523.25, 587.33, 659.25, 783.99, 1046.50, 783.99, 659.25, 587.33,
    523.25, 659.25, 783.99, 659.25, 587.33, 523.25, 440.00, 0
  ];
  var BASS = [130.81, 174.61, 196.00, 130.81];

  function ensureAudio() {
    if (!audioCtx) {
      var AC = window.AudioContext || window.webkitAudioContext;
      if (AC) audioCtx = new AC();
    }
    if (audioCtx && audioCtx.state === 'suspended') audioCtx.resume();
  }
  function tone(freq, dur, type, vol, when, glideTo) {
    if (!audioCtx || !freq) return;
    var t = (when || audioCtx.currentTime);
    var osc = audioCtx.createOscillator(), g = audioCtx.createGain();
    osc.type = type; osc.frequency.setValueAtTime(freq, t);
    if (glideTo) osc.frequency.exponentialRampToValueAtTime(glideTo, t + dur);
    g.gain.setValueAtTime(0.0001, t);
    g.gain.exponentialRampToValueAtTime(vol, t + 0.03);
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    osc.connect(g); g.connect(audioCtx.destination);
    osc.start(t); osc.stop(t + dur + 0.05);
  }
  function musicTick() {
    if (!musicOn || !playing || !audioCtx) return;
    var step = musicStep % MELODY.length;
    tone(MELODY[step], 0.34, 'triangle', 0.055);
    if (step % 8 === 0) tone(BASS[(step / 8) | 0], 1.4, 'sine', 0.045);
    musicStep++;
    var tempo = (current === 8) ? 285 : 395; /* dance scene is perkier */
    musicTimer = setTimeout(musicTick, tempo);
  }
  function startMusic() {
    if (!musicOn || !audioCtx || musicTimer) return;
    musicTick();
  }
  function stopMusic() {
    if (musicTimer) { clearTimeout(musicTimer); musicTimer = null; }
  }
  function popSound(n) {
    if (!audioCtx || !musicOn) return;
    tone(360 + n * 110, 0.16, 'sine', 0.16, null, 700 + n * 140);
  }
  function successSound() {
    if (!audioCtx || !musicOn) return;
    var notes = [523.25, 659.25, 783.99, 1046.50], now = audioCtx.currentTime;
    notes.forEach(function (f, i) { tone(f, 0.32, 'triangle', 0.12, now + i * 0.09); });
  }

  /* ---------- Film flow ---------- */
  function updateColorProgress() {
    var unlocked = {};
    SCENES.forEach(function (s, i) { if (s.color && i <= current) unlocked[s.color] = true; });
    if (current >= 7) COLOR_ORDER.forEach(function (c) { unlocked[c] = true; });
    cdots.forEach(function (d) {
      d.classList.toggle('is-on', !!unlocked[d.getAttribute('data-color')]);
    });
  }

  function stopLyrics() {
    if (lyricTimer) { clearInterval(lyricTimer); lyricTimer = null; }
  }
  function startLyrics() {
    stopLyrics();
    var lines = scenesEls[8].querySelectorAll('.lyric');
    var idx = 0;
    function show(i) {
      lines.forEach(function (el, j) { el.classList.toggle('is-on', j === i); });
    }
    show(0);
    lyricTimer = setInterval(function () {
      if (!playing) return;
      idx = (idx + 1) % lines.length;
      show(idx);
      spawnConfetti(10);
    }, 7200);
  }

  function resetTapState(sceneEl) {
    tapCount = 0; tapDone = false;
    sceneEl.querySelectorAll('.tap-target').forEach(function (b) { b.classList.remove('is-done'); });
    sceneEl.querySelectorAll('.count-stars span').forEach(function (s) { s.classList.remove('is-lit'); });
  }

  function goToScene(idx, speakIt) {
    current = Math.max(0, Math.min(SCENES.length - 1, idx));
    var cfg = SCENES[current];
    stopLyrics();

    scenesEls.forEach(function (el, i) { el.classList.toggle('is-active', i === current); });
    resetTapState(scenesEls[current]);

    captionText.innerHTML = cfg.caption;
    if (cfg.colorWord) {
      colorWordEl.textContent = cfg.colorWord;
      colorWordEl.style.background = cfg.colorBg;
      colorWordEl.style.color = (cfg.color === 'yellow') ? '#5a3c00' : '#fff';
      colorWordEl.classList.add('is-show');
    } else {
      colorWordEl.classList.remove('is-show');
    }
    if (cfg.hint && started) {
      hintPill.textContent = cfg.hint;
      hintPill.classList.add('is-show');
    } else {
      hintPill.classList.remove('is-show');
    }

    updateColorProgress();
    chapterBtns.forEach(function (b, i) {
      b.classList.toggle('is-active', i === current);
      b.classList.toggle('is-done', i < current);
    });

    progressFill.style.width = '0%';
    remainingMs = cfg.duration;
    endsAt = Date.now() + remainingMs;

    if (current === 8) { startLyrics(); spawnConfetti(44); }
    if (speakIt && playing) speak(cfg.say);
  }

  /* progress ticker */
  setInterval(function () {
    if (!started || !playing) return;
    var cfg = SCENES[current];
    var left = endsAt - Date.now();
    var pct = Math.max(0, Math.min(100, (1 - left / cfg.duration) * 100));
    progressFill.style.width = pct + '%';
    if (left <= 0) {
      if (current < SCENES.length - 1) {
        goToScene(current + 1, true);
      } else {
        pauseFilm(true);
      }
    }
  }, 100);

  /* ---------- Play / pause ---------- */
  var ICON_PLAY = '<path d="M8 5v14l11-7z" fill="currentColor"/>';
  var ICON_PAUSE = '<path d="M7 5h4v14H7zM13 5h4v14h-4z" fill="currentColor"/>';
  var ICON_REPLAY = '<path d="M12 5V1L7 6l5 5V7a6 6 0 1 1-6 6H4a8 8 0 1 0 8-8z" fill="currentColor"/>';

  function refreshPlayBtn() {
    if (!started) { playIcon.innerHTML = ICON_PLAY; playLabel.textContent = 'Смотреть'; }
    else if (playing) { playIcon.innerHTML = ICON_PAUSE; playLabel.textContent = 'Пауза'; }
    else if (current === SCENES.length - 1 && remainingMs <= 0) { playIcon.innerHTML = ICON_REPLAY; playLabel.textContent = 'Ещё раз'; }
    else { playIcon.innerHTML = ICON_PLAY; playLabel.textContent = 'Продолжить'; }
  }

  function startFilm(fromBeginning) {
    ensureAudio();
    titleScreen.classList.add('is-hidden');
    var wasStarted = started;
    started = true;
    playing = true;
    stage.classList.remove('is-paused');
    if (fromBeginning || !wasStarted) {
      goToScene(0, true);
    } else {
      endsAt = Date.now() + remainingMs;
      if (remainingMs > SCENES[current].duration * 0.55) speak(SCENES[current].say);
    }
    startMusic();
    refreshPlayBtn();
  }

  function pauseFilm(ended) {
    if (playing) remainingMs = Math.max(0, endsAt - Date.now());
    if (ended) remainingMs = 0;
    playing = false;
    stage.classList.add('is-paused');
    stopMusic(); stopVoice();
    refreshPlayBtn();
  }

  function togglePlay() {
    if (!started) { startFilm(true); return; }
    if (playing) { pauseFilm(false); return; }
    if (current === SCENES.length - 1 && remainingMs <= 0) { startFilm(true); return; }
    startFilm(false);
  }

  function jumpTo(idx) {
    if (!started) {
      started = true;
      titleScreen.classList.add('is-hidden');
    }
    ensureAudio();
    goToScene(idx, playing);
    if (playing) { stopMusic(); startMusic(); }
    refreshPlayBtn();
  }

  /* ---------- Tap interactions ---------- */
  function restartPopAnim() {
    countPop.classList.remove('is-show');
    void countPop.offsetWidth; /* reflow */
    countPop.classList.add('is-show');
  }
  function burstStars(btn) {
    var sr = stage.getBoundingClientRect(), br = btn.getBoundingClientRect();
    var cx = ((br.left + br.width / 2 - sr.left) / sr.width) * 100;
    var cy = ((br.top + br.height / 2 - sr.top) / sr.height) * 100;
    var colors = ['#FFD23F', '#FF5757', '#58B93C', '#4FA3E3', '#9B5DE5', '#FF9F45'];
    for (var i = 0; i < 12; i++) {
      var s = document.createElement('span');
      s.className = 'burst-star';
      s.style.left = cx + '%'; s.style.top = cy + '%';
      var ang = (Math.PI * 2 * i) / 12 + Math.random() * 0.3;
      var dist = 9 + Math.random() * 9;
      s.style.setProperty('--dx', (Math.cos(ang) * dist) + 'cqw');
      s.style.setProperty('--dy', (Math.sin(ang) * dist) + 'cqw');
      s.style.background = colors[i % colors.length];
      stage.appendChild(s);
      (function (el) { setTimeout(function () { el.remove(); }, 900); })(s);
    }
  }
  function bounceHero(sceneEl) {
    var bob = sceneEl.querySelector('.hop-on-active .bob') || sceneEl.querySelector('.bob');
    if (bob && bob.animate) {
      bob.animate([
        { transform: 'translateY(0) scaleY(1)' },
        { transform: 'translateY(-16%) scaleY(1.05)' },
        { transform: 'translateY(0) scaleY(.92)' },
        { transform: 'translateY(-6%) scaleY(1)' },
        { transform: 'translateY(0) scaleY(1)' }
      ], { duration: 620, easing: 'ease-out' });
      setTimeout(function () { bob.getAnimations().forEach(function (a) { a.cancel(); }); }, 700);
    }
  }

  document.querySelectorAll('.tap-target').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var sceneEl = btn.closest('.scene');
      var sceneIdx = scenesEls.indexOf(sceneEl);
      if (!started || sceneIdx !== current || tapDone) return;
      var cfg = SCENES[current];
      var needed = cfg.taps || 3;
      tapCount++;

      countPop.textContent = COUNT_WORDS[Math.min(tapCount, COUNT_WORDS.length) - 1];
      restartPopAnim();
      popSound(tapCount);
      bounceHero(sceneEl);

      sceneEl.querySelectorAll('.count-stars span').forEach(function (s) {
        if (parseInt(s.getAttribute('data-n'), 10) === tapCount) s.classList.add('is-lit');
      });

      if (tapCount >= needed) {
        tapDone = true;
        btn.classList.add('is-done');
        successSound();
        burstStars(btn);
        hintPill.textContent = 'Ура! Получилось!';
        setTimeout(function () { hintPill.classList.remove('is-show'); }, 2200);
        /* reward pace: move on a bit sooner */
        if (playing) {
          var left = endsAt - Date.now();
          if (left > 3600) endsAt = Date.now() + 3400;
        }
      } else {
        hintPill.textContent = COUNT_WORDS[tapCount - 1].replace('!', '') + '! Так: ' + (needed - tapCount) + (needed - tapCount === 1 ? ' ещё раз!' : ' ещё раза!');
      }
    });
  });

  /* ---------- Confetti (dance scene) ---------- */
  function spawnConfetti(n) {
    var box = scenesEls[8].querySelector('.confetti-box');
    if (!box) return;
    var colors = ['#FF5757', '#FF9F45', '#FFD23F', '#58B93C', '#4FA3E3', '#9B5DE5', '#FF7BAC'];
    for (var i = 0; i < n; i++) {
      var c = document.createElement('span');
      c.className = 'confetti';
      c.style.left = (Math.random() * 98) + '%';
      c.style.background = colors[i % colors.length];
      c.style.animationDuration = (2.6 + Math.random() * 2.2) + 's';
      c.style.animationDelay = (Math.random() * 0.9) + 's';
      if (Math.random() > 0.5) c.style.borderRadius = '50%';
      box.appendChild(c);
    }
    setTimeout(function () { box.innerHTML = ''; }, 6500);
  }

  /* ---------- Controls ---------- */
  playBtn.addEventListener('click', togglePlay);
  bigPlayBtn.addEventListener('click', function () { startFilm(true); });
  replayBtn.addEventListener('click', function () { ensureAudio(); startFilm(true); });
  prevBtn.addEventListener('click', function () { jumpTo(current - 1); });
  nextBtn.addEventListener('click', function () { jumpTo(current + 1); });

  voiceBtn.addEventListener('click', function () {
    voiceOn = !voiceOn;
    voiceBtn.classList.toggle('is-on', voiceOn);
    voiceBtn.setAttribute('aria-pressed', String(voiceOn));
    if (!voiceOn) stopVoice();
    else if (playing) speak(SCENES[current].say);
  });
  musicBtn.addEventListener('click', function () {
    musicOn = !musicOn;
    musicBtn.classList.toggle('is-on', musicOn);
    musicBtn.setAttribute('aria-pressed', String(musicOn));
    if (!musicOn) stopMusic();
    else { ensureAudio(); if (playing) startMusic(); popSound(2); }
  });

  fsBtn.addEventListener('click', function () {
    var shell = document.getElementById('stageShell');
    if (document.fullscreenElement) { document.exitFullscreen(); }
    else if (shell.requestFullscreen) { shell.requestFullscreen(); }
  });

  document.addEventListener('keydown', function (e) {
    if (!started) return;
    var tag = (e.target && e.target.tagName) || '';
    if (tag === 'INPUT' || tag === 'TEXTAREA') return;
    if (e.key === 'ArrowRight') jumpTo(current + 1);
    else if (e.key === 'ArrowLeft') jumpTo(current - 1);
    else if (e.key === ' ' && tag !== 'BUTTON') { e.preventDefault(); togglePlay(); }
  });

  document.addEventListener('visibilitychange', function () {
    if (document.hidden && playing) pauseFilm(false);
  });

  /* ---------- Init ---------- */
  stage.classList.add('is-paused');
  goToScene(0, false);
  refreshPlayBtn();
})();
