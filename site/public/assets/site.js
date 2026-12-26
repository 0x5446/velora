(function () {
  var i18nEl = document.getElementById('i18n-data');
  if (!i18nEl) return;
  var i18n = JSON.parse(i18nEl.textContent || '{}');

  // 1. Animated 26-bar waveform
  var wave = document.getElementById('hero-wave');
  if (wave) {
    var heights = [10, 16, 24, 18, 32, 26, 38, 22, 40, 30, 18, 36, 42, 28, 34, 20, 38, 26, 32, 16, 28, 22, 14, 20, 14, 10];
    heights.forEach(function (h, idx) {
      var bar = document.createElement('span');
      bar.style.height = h + 'px';
      bar.style.animationDelay = (idx * 0.065).toFixed(3) + 's';
      wave.appendChild(bar);
    });
  }

  var currentLang = 'en';

  // 2. Reliable copy helper with execCommand fallback & timer deduplication
  function fallbackCopyText(text) {
    try {
      var ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      var ok = document.execCommand('copy');
      document.body.removeChild(ta);
      return !!ok;
    } catch (e) {
      return false;
    }
  }

  function resetCopyButton(btn) {
    if (btn._copyTimer) {
      clearTimeout(btn._copyTimer);
      btn._copyTimer = null;
    }
    btn.classList.remove('copied');
    btn.textContent = (i18n[currentLang] && i18n[currentLang].copy) || 'Copy';
  }

  function showCopyFeedback(btn, ok) {
    if (btn._copyTimer) {
      clearTimeout(btn._copyTimer);
    }
    var dict = i18n[currentLang] || i18n.en;
    if (ok) {
      btn.textContent = dict.copied || 'Copied ✓';
      btn.classList.add('copied');
    } else {
      btn.textContent = dict.copy_failed || 'Copy failed';
      btn.classList.remove('copied');
    }
    btn._copyTimer = setTimeout(function () {
      resetCopyButton(btn);
    }, 1600);
  }

  document.querySelectorAll('.copy-btn').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var text = btn.getAttribute('data-copy') || '';
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(
          function () { showCopyFeedback(btn, true); },
          function () { showCopyFeedback(btn, fallbackCopyText(text)); }
        );
      } else {
        showCopyFeedback(btn, fallbackCopyText(text));
      }
    });
  });

  // 3. 5 Interactive Polishing Scenarios
  var scenarios = [
    {
      id: 'cursor',
      tabEn: 'Cursor / IDE', tabZh: 'Cursor 写代码',
      app: 'Cursor · code',
      latency: '0.35s', reuse: 84,
      highlightsEn: 'Self-correction (30 → 60) · Clean 1-2-3 list · TypeScript / JWT / Vitest preserved',
      highlightsZh: '口误自纠（30 → 60）· 自动 1-2-3 列表 · 保留 TypeScript / JWT / Vitest',
      raw: 'um refactor the auth middleware in typescript to fix three things first add rate limiting with redis actually make it 60 requests per minute not 30 second validate jwt expiry strictly and third add unit tests using vitest',
      out: 'Refactor the auth middleware in TypeScript to fix three things:\n\n1. Add rate limiting with Redis (60 requests per minute).\n2. Validate JWT expiry strictly.\n3. Add unit tests using Vitest.'
    },
    {
      id: 'slack',
      tabEn: 'Slack / Chat', tabZh: 'Slack 聊天',
      app: 'Slack · chat',
      latency: '0.28s', reuse: 79,
      highlightsEn: 'Fillers removed · Natural casual prose · Zero forced bullet spam',
      highlightsZh: '清除口头禅 · 自然聊天语气 · 绝不强行套列表',
      raw: "hey uh just a quick heads up I looked into the redis spike from this morning and it looks like the retry loop wasn't backing off properly so I'm pushing a fix right after lunch",
      out: "Hey, quick heads-up: I looked into the Redis spike from this morning, and it looks like the retry loop wasn't backing off properly. I'm pushing a fix right after lunch."
    },
    {
      id: 'email',
      tabEn: 'Long Email', tabZh: '长邮件分段',
      app: 'Mail · email',
      latency: '0.42s', reuse: 86,
      highlightsEn: 'Topic-aware paragraphing · Embedded numbered items · Self-correction applied',
      highlightsZh: '按主题自动分段 · 嵌入式编号条目 · 日期口误自纠',
      raw: 'hi alex thanks for the architecture review yesterday before we cut the release branch on tuesday sorry thursday could we align on two items first confirming the notarization pipeline runs cleanly in github actions second verifying the 16 gigabyte macbook memory ceiling under idle unload let me know if 2 pm works for a quick sync',
      out: 'Hi Alex,\n\nThanks for the architecture review yesterday. Before we cut the release branch on Thursday, could we align on two items:\n\n1. Confirming the notarization pipeline runs cleanly in GitHub Actions.\n2. Verifying the 16 GB MacBook memory ceiling under idle unload.\n\nLet me know if 2 PM works for a quick sync.'
    },
    {
      id: 'bilingual',
      tabEn: 'Bilingual ZH-EN', tabZh: '中英混说',
      app: 'Cursor · code',
      latency: '0.36s', reuse: 83,
      highlightsEn: 'Seamless ZH-EN code-switching · Preserves MLX / Metal / Hardened Runtime',
      highlightsZh: '流畅中英混说 · 保留 MLX / Metal / Hardened Runtime 专词',
      raw: '嗯 帮我看一下这个 swift 6 的 build 报错 主要有两点 第一 mlx 的 metal shader 在命令行 swift test 里编不过 必须走 xcodebuild 第二 hardened runtime 的 entitlements 里不能加 screen recording 只能留音频输入权限',
      out: '帮我看一下这个 Swift 6 的构建报错，主要有两点：\n\n1. MLX 的 Metal Shader 在命令行 `swift test` 里编不过，必须走 `xcodebuild`。\n2. Hardened Runtime 的 entitlements 里不能加 Screen Recording，只能留音频输入权限。'
    },
    {
      id: 'translate',
      tabEn: 'Two-Step Translate', tabZh: '双步流式翻译',
      app: 'Fn ⇧ · ZH → EN',
      latency: '0.44s', reuse: 81,
      highlightsEn: 'Step 1: Polished source instant · Step 2: Streaming translation · ⌘⏎ inserts',
      highlightsZh: '第 1 步秒出润色原文 · 第 2 步流式译文 · ⌘⏎ 一键上屏',
      raw: '嗯 跟进一下昨天的评审 我们已经把本地润色模型的体积压到了 1.35 GB 并且加上了空闲十分钟自动卸载显存 明天上午可以发 beta 给社区测试',
      out: "【Polished Source】\n跟进一下昨天的评审：我们已经把本地润色模型的体积压到了 1.35 GB，并加上了空闲 10 分钟自动卸载显存，明天上午可以发 Beta 给社区测试。\n\n【Streaming Translation → EN】\nFollowing up on yesterday's review: we cut the local polishing model down to 1.35 GB and added automatic GPU unload after 10 minutes idle. We're ready to ship the beta to the community tomorrow morning."
    }
  ];

  var activeScenario = 0;
  var simTimers = [];

  function clearSimTimers() {
    simTimers.forEach(clearTimeout);
    simTimers = [];
  }

  function renderScenarioTabs() {
    var wrap = document.getElementById('sim-tabs');
    if (!wrap) return;
    var existing = wrap.querySelectorAll('button[role="tab"]');
    if (existing.length === scenarios.length) {
      scenarios.forEach(function (sc, idx) {
        var btn = existing[idx];
        var selected = idx === activeScenario;
        btn.setAttribute('aria-selected', selected ? 'true' : 'false');
        btn.className = 'sim-tab' + (selected ? ' active' : '');
        btn.textContent = currentLang === 'zh' ? sc.tabZh : sc.tabEn;
      });
      return;
    }
    wrap.textContent = '';
    scenarios.forEach(function (sc, idx) {
      var btn = document.createElement('button');
      var selected = idx === activeScenario;
      btn.type = 'button';
      btn.setAttribute('role', 'tab');
      btn.setAttribute('aria-selected', selected ? 'true' : 'false');
      btn.className = 'sim-tab' + (selected ? ' active' : '');
      btn.textContent = currentLang === 'zh' ? sc.tabZh : sc.tabEn;
      btn.addEventListener('click', function () {
        activeScenario = idx;
        renderScenarioTabs();
        playScenario(sc, true);
      });
      wrap.appendChild(btn);
    });
  }

  function playScenario(sc, animate) {
    clearSimTimers();
    var rawEl = document.getElementById('sim-raw');
    var outEl = document.getElementById('sim-polished');
    var timerEl = document.getElementById('sim-timer');
    var reuseFill = document.getElementById('sim-reuse-fill');
    var reusePct = document.getElementById('sim-reuse-pct');
    document.getElementById('sim-app-tag').textContent = sc.app;
    document.getElementById('sim-highlights').textContent = currentLang === 'zh' ? sc.highlightsZh : sc.highlightsEn;

    if (!animate || window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
      rawEl.textContent = sc.raw;
      outEl.textContent = sc.out;
      timerEl.textContent = sc.latency;
      reuseFill.style.width = sc.reuse + '%';
      reusePct.textContent = sc.reuse + '%';
      return;
    }

    rawEl.textContent = '';
    outEl.textContent = currentLang === 'zh' ? '正在后台抢跑滚动草稿…' : 'Generating rolling draft while speaking…';
    timerEl.textContent = '0.00s';
    reuseFill.style.width = '12%';
    reusePct.textContent = '12%';

    var words = sc.raw.split(' ');
    var idx = 0;
    function stepRaw() {
      idx += Math.max(2, Math.ceil(words.length / 10));
      rawEl.textContent = words.slice(0, idx).join(' ');
      var frac = Math.min(1, idx / words.length);
      var pct = Math.round(12 + frac * (sc.reuse - 12));
      reuseFill.style.width = pct + '%';
      reusePct.textContent = pct + '%';
      if (idx < words.length) {
        simTimers.push(setTimeout(stepRaw, 70));
      } else {
        simTimers.push(setTimeout(function () {
          timerEl.textContent = sc.latency;
          reuseFill.style.width = sc.reuse + '%';
          reusePct.textContent = sc.reuse + '%';
          outEl.textContent = sc.out;
        }, 190));
      }
    }
    stepRaw();
  }

  var replayBtn = document.getElementById('sim-replay');
  if (replayBtn) {
    replayBtn.addEventListener('click', function () {
      playScenario(scenarios[activeScenario], true);
    });
  }

  // 4. RAM Tier Explorer
  var tiers = {
    '8gb': {
      asrEn: 'Streaming X-ASR (CPU)', asrZh: '流式 X-ASR（CPU）',
      asrSubEn: '~140 MB int8 · 480 ms live captions · Low-RAM safe',
      asrSubZh: '约 140 MB int8 · 480 ms 实时字幕 · 8 GB 机型友好',
      pol: 'Velora-Polish-1.7B-v7.2-OSS',
      polSubEn: 'Apache-2.0 · 6-bit MLX · 1.35 GB on disk',
      polSubZh: 'Apache-2.0 · 6-bit MLX · 占用约 1.35 GB',
      lat: '~0.30s',
      latSubEn: 'Speculative Self-Drafting on Apple Silicon',
      latSubZh: 'Apple Silicon 端侧投机自草稿加速',
      memEn: '10 min Auto-Unload', memZh: '10 分钟自动卸载',
      memSubEn: 'Frees ~1.4 GB GPU RAM automatically; 0 ms X-ASR wake',
      memSubZh: '空闲自动释放约 1.4 GB 显存；唤醒时 X-ASR 零等待'
    },
    '16gb': {
      asrEn: 'Qwen3-ASR 0.6B / X-ASR', asrZh: 'Qwen3-ASR 0.6B / X-ASR',
      asrSubEn: '0.6B MLX (EN/Multilingual) or 140 MB X-ASR (ZH-EN)',
      asrSubZh: '英文推荐 0.6B MLX；中英推荐 140 MB 流式 X-ASR',
      pol: 'Velora-Polish-1.7B-v7.2-OSS',
      polSubEn: 'Apache-2.0 · 6-bit MLX · 1.35 GB on disk',
      polSubZh: 'Apache-2.0 · 6-bit MLX · 占用约 1.35 GB',
      lat: '~0.30s',
      latSubEn: '75–85% draft token reuse · Ideal daily-driver balance',
      latSubZh: '75–85% 草稿复用 · 主力 16 GB 开发机最佳平衡',
      memEn: '10 min Auto-Unload', memZh: '10 分钟自动卸载',
      memSubEn: 'Coexists smoothly with Xcode, Docker & Chrome',
      memSubZh: '与 Xcode、Docker、Chrome 和平共处不抢内存'
    },
    '24gb': {
      asrEn: 'Silero VAD v6.3 + Qwen3-ASR 1.7B', asrZh: 'Silero VAD v6.3 + Qwen3-ASR 1.7B',
      asrSubEn: 'Pause-chunked MLX ASR · Strongest EN/ZH/code-switch accuracy',
      asrSubZh: '停顿分块 MLX 识别 · 中英混说与复杂术语最高精度',
      pol: 'Velora-Polish-4B-v7.2-OSS',
      polSubEn: 'Apache-2.0 · 6-bit MLX · 3.1 GB on disk',
      polSubZh: 'Apache-2.0 · 6-bit MLX · 占用约 3.1 GB',
      lat: '~0.45s',
      latSubEn: 'Flagship nuance, self-correction & long-form structure',
      latSubZh: '旗舰级口误自纠、长段结构与双语翻译质量',
      memEn: '10 min Auto-Unload', memZh: '10 分钟自动卸载',
      memSubEn: 'Configurable: 5m / 10m / 30m / Never (Always Warm)',
      memSubZh: '可配置：5 分钟 / 10 分钟 / 30 分钟 / 永不常驻'
    }
  };
  var activeTier = '16gb';

  function renderTier() {
    var t = tiers[activeTier];
    var zh = currentLang === 'zh';
    document.getElementById('t-asr').textContent = zh ? t.asrZh : t.asrEn;
    document.getElementById('t-asr-sub').textContent = zh ? t.asrSubZh : t.asrSubEn;
    document.getElementById('t-pol').textContent = t.pol;
    document.getElementById('t-pol-sub').textContent = zh ? t.polSubZh : t.polSubEn;
    document.getElementById('t-lat').textContent = t.lat;
    document.getElementById('t-lat-sub').textContent = zh ? t.latSubZh : t.latSubEn;
    document.getElementById('t-mem').textContent = zh ? t.memZh : t.memEn;
    document.getElementById('t-mem-sub').textContent = zh ? t.memSubZh : t.memSubEn;
  }

  document.querySelectorAll('.tier-pill').forEach(function (pill) {
    pill.addEventListener('click', function () {
      activeTier = pill.getAttribute('data-tier');
      document.querySelectorAll('.tier-pill').forEach(function (p) {
        var active = p === pill;
        p.classList.toggle('active', active);
        p.setAttribute('aria-pressed', active ? 'true' : 'false');
      });
      renderTier();
    });
  });

  // 5. Language switcher
  function setLang(lang, persist) {
    currentLang = lang === 'zh' ? 'zh' : 'en';
    var dict = i18n[currentLang] || i18n.en;
    document.documentElement.lang = currentLang === 'zh' ? 'zh-Hans' : 'en';
    if (dict.page_title) {
      document.title = dict.page_title;
    }

    var enBtn = document.getElementById('lang-en');
    var zhBtn = document.getElementById('lang-zh');
    enBtn.classList.toggle('active', currentLang === 'en');
    zhBtn.classList.toggle('active', currentLang === 'zh');
    enBtn.setAttribute('aria-pressed', currentLang === 'en' ? 'true' : 'false');
    zhBtn.setAttribute('aria-pressed', currentLang === 'zh' ? 'true' : 'false');

    document.querySelectorAll('.copy-btn').forEach(resetCopyButton);
    document.querySelectorAll('[data-i18n]').forEach(function (el) {
      var key = el.getAttribute('data-i18n');
      if (dict[key]) {
        el.textContent = dict[key];
      }
    });

    renderScenarioTabs();
    playScenario(scenarios[activeScenario], false);
    renderTier();
    if (persist) {
      try { localStorage.setItem('velora_site_lang', currentLang); } catch (e) {}
    }
  }

  document.getElementById('lang-en').addEventListener('click', function () { setLang('en', true); });
  document.getElementById('lang-zh').addEventListener('click', function () { setLang('zh', true); });

  var saved = null;
  try { saved = localStorage.getItem('velora_site_lang'); } catch (e) {}
  var initial = saved || ((navigator.language || '').toLowerCase().indexOf('zh') === 0 ? 'zh' : 'en');
  setLang(initial, false);
})();
