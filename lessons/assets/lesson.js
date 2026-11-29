/*
 * Proxy Quest lesson runtime. Vanilla JS, no dependencies, works offline.
 *
 *   1. Copy buttons            .codeblock .copy-btn
 *   2. Zig highlighter         pre code.language-zig  -> span.tok-*
 *   3. Progress (localStorage) body[data-stage], [data-mark-complete],
 *                              li[data-stage], [data-project] + [data-progress-*]
 *   4. "On this page" TOC      nav[data-toc] filled from h2s inside .lesson
 *   5. Theme toggle            button appended to .topbar__inner
 *
 * Markup contract is documented in the comment at the top of lessons/_template.html.
 */
(function () {
  'use strict';

  var STORAGE_KEY = 'proxy-quest:progress:v1';

  function $$(selector, root) {
    return Array.prototype.slice.call((root || document).querySelectorAll(selector));
  }

  /* ---------- 3. Progress ------------------------------------------------- */

  // Shape: { "01-xray/03": true, ... }
  function loadProgress() {
    try {
      var parsed = JSON.parse(window.localStorage.getItem(STORAGE_KEY) || '{}');
      return parsed && typeof parsed === 'object' ? parsed : {};
    } catch (e) {
      return {};
    }
  }

  function saveProgress(progress) {
    try {
      window.localStorage.setItem(STORAGE_KEY, JSON.stringify(progress));
    } catch (e) {
      // Storage unavailable (private mode, quota): progress just won't persist.
    }
  }

  function renderProgress() {
    var progress = loadProgress();

    // Stage list items: sidebar on lesson pages, cards on the index page.
    $$('li[data-stage]').forEach(function (li) {
      li.classList.toggle('is-done', !!progress[li.getAttribute('data-stage')]);
    });

    // "Mark stage complete" button for the page's own stage.
    var pageStage = document.body.getAttribute('data-stage');
    var pageDone = !!(pageStage && progress[pageStage]);
    $$('[data-mark-complete]').forEach(function (btn) {
      btn.setAttribute('aria-pressed', pageDone ? 'true' : 'false');
      btn.textContent = pageDone ? 'Stage complete ✓ (undo)' : 'Mark stage complete';
    });

    // Per-project progress bars on the index page.
    $$('[data-project]').forEach(function (project) {
      var id = project.getAttribute('data-project');
      var items = $$('li[data-stage^="' + id + '/"]', project);
      var done = items.filter(function (li) {
        return !!progress[li.getAttribute('data-stage')];
      }).length;
      var total = items.length;
      var pct = total ? Math.round((done / total) * 100) : 0;

      var fill = project.querySelector('[data-progress-fill]');
      if (fill) fill.style.width = pct + '%';

      var bar = project.querySelector('[data-progress-bar]');
      if (bar) {
        bar.setAttribute('aria-valuemin', '0');
        bar.setAttribute('aria-valuemax', String(total));
        bar.setAttribute('aria-valuenow', String(done));
      }

      var text = project.querySelector('[data-progress-text]');
      if (text) text.textContent = done + ' of ' + total + ' ' + (project.getAttribute('data-progress-noun') || 'stages complete');
    });
  }

  function onMarkCompleteClick() {
    var stage = document.body.getAttribute('data-stage');
    if (!stage) return;
    var progress = loadProgress();
    if (progress[stage]) {
      delete progress[stage];
    } else {
      progress[stage] = true;
    }
    saveProgress(progress);
    renderProgress();
  }

  function initProgress() {
    $$('[data-mark-complete]').forEach(function (btn) {
      btn.addEventListener('click', onMarkCompleteClick);
    });
    renderProgress();
    // Keep other open tabs in sync.
    window.addEventListener('storage', function (e) {
      if (e.key === STORAGE_KEY) renderProgress();
    });
  }

  /* ---------- 1. Copy buttons -------------------------------------------- */

  function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(text);
    }
    return new Promise(function (resolve, reject) {
      var ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      var ok = false;
      try {
        ok = document.execCommand('copy');
      } catch (e) {
        ok = false;
      }
      document.body.removeChild(ta);
      if (ok) resolve();
      else reject(new Error('copy failed'));
    });
  }

  function flashButton(btn, label) {
    if (!btn._label) btn._label = btn.textContent;
    btn.textContent = label;
    btn.classList.add('is-copied');
    clearTimeout(btn._flashTimer);
    btn._flashTimer = setTimeout(function () {
      btn.textContent = btn._label;
      btn.classList.remove('is-copied');
    }, 1600);
  }

  function initCopyButtons() {
    $$('.codeblock').forEach(function (block) {
      var btn = block.querySelector('.copy-btn');
      var code = block.querySelector('pre code');
      if (!btn || !code) return;
      btn.addEventListener('click', function () {
        copyText(code.textContent).then(
          function () { flashButton(btn, 'Copied'); },
          function () { flashButton(btn, 'Copy failed'); }
        );
      });
    });
  }

  /* ---------- 2. Zig highlighter ----------------------------------------- */

  // One master regex; each capture group is one token class (see ZIG_CLASSES).
  // Order matters: comments and strings must be matched before anything inside them.
  var ZIG_TOKEN = new RegExp(
    [
      '(\\/\\/[^\\n]*)',                                  // 1 comment (incl. /// doc comments)
      '(\\\\\\\\[^\\n]*)',                                  // 2 multiline string line
      '("(?:\\\\.|[^"\\\\\\n])*")',                          // 3 string
      "('(?:\\\\.|[^'\\\\\\n])*')",                          // 4 char literal
      '(@[A-Za-z_]\\w*)',                                 // 5 builtin: @import, @intCast
      '(\\b(?:0[xX][\\da-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\\d[\\d_]*(?:\\.\\d[\\d_]*)?(?:[eE][+-]?\\d+)?)\\b)', // 6 number
      '(\\b(?:align|allowzero|and|anyframe|asm|async|await|break|catch|comptime|const|continue|defer|else|enum|errdefer|error|export|extern|fn|for|if|inline|noalias|noinline|nosuspend|opaque|or|orelse|packed|pub|resume|return|struct|suspend|switch|test|threadlocal|try|union|unreachable|usingnamespace|var|volatile|while|linksection|null|undefined|true|false)\\b)', // 7 keyword
      '(\\b(?:bool|void|anyerror|anyopaque|anytype|type|noreturn|comptime_int|comptime_float|usize|isize|c_int|c_uint|f16|f32|f64|f80|f128|u\\d+|i\\d+)\\b)', // 8 primitive type
      '(\\b[A-Z][a-z]\\w*)',                              // 9 PascalCase type
      '(\\b[A-Za-z_]\\w*(?=\\s*\\())'                     // 10 function call
    ].join('|'),
    'g'
  );

  var ZIG_CLASSES = [
    'tok-comment',
    'tok-string',
    'tok-string',
    'tok-string',
    'tok-builtin',
    'tok-number',
    'tok-keyword',
    'tok-type',
    'tok-type',
    'tok-function'
  ];

  function escapeHtml(s) {
    return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }

  function highlightZig(source) {
    var out = '';
    var last = 0;
    var m;
    ZIG_TOKEN.lastIndex = 0;
    while ((m = ZIG_TOKEN.exec(source)) !== null) {
      out += escapeHtml(source.slice(last, m.index));
      var cls = null;
      for (var i = 1; i < m.length; i++) {
        if (m[i] !== undefined) {
          cls = ZIG_CLASSES[i - 1];
          break;
        }
      }
      out += cls
        ? '<span class="' + cls + '">' + escapeHtml(m[0]) + '</span>'
        : escapeHtml(m[0]);
      last = m.index + m[0].length;
    }
    return out + escapeHtml(source.slice(last));
  }

  function initHighlighting() {
    $$('pre code.language-zig').forEach(function (code) {
      code.innerHTML = highlightZig(code.textContent);
    });
  }

  /* ---------- 4. On this page -------------------------------------------- */

  function slugify(text) {
    return text.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '') || 'section';
  }

  function initToc() {
    var nav = document.querySelector('nav[data-toc]');
    var lesson = document.querySelector('.lesson');
    if (!nav || !lesson) return;

    var headings = $$('h2', lesson);
    if (!headings.length) return;

    var list = document.createElement('ol');
    headings.forEach(function (h) {
      if (!h.id) {
        var base = slugify(h.textContent);
        var id = base;
        var n = 2;
        while (document.getElementById(id)) id = base + '-' + n++;
        h.id = id;
      }
      var li = document.createElement('li');
      var a = document.createElement('a');
      a.href = '#' + h.id;
      a.textContent = h.textContent.trim();
      li.appendChild(a);
      list.appendChild(li);
    });

    var title = document.createElement('p');
    title.className = 'toc__title';
    title.textContent = 'On this page';

    nav.innerHTML = '';
    nav.appendChild(title);
    nav.appendChild(list);

    // Highlight the section currently in view (nice to have).
    if ('IntersectionObserver' in window) {
      var links = {};
      $$('a', list).forEach(function (a) {
        links[a.getAttribute('href').slice(1)] = a;
      });
      var observer = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          if (!entry.isIntersecting || !links[entry.target.id]) return;
          Object.keys(links).forEach(function (k) {
            links[k].classList.remove('is-active');
          });
          links[entry.target.id].classList.add('is-active');
        });
      }, { rootMargin: '0px 0px -70% 0px' });
      headings.forEach(function (h) {
        observer.observe(h);
      });
    }
  }

  /* ---------- boot ------------------------------------------------------- */

  /* ---------- 5. Theme toggle --------------------------------------------- */
  // The <head> of each page applies a saved choice before first paint (no
  // flash). With no saved choice, the OS preference decides. The button flips
  // between light and dark and remembers the choice.
  var THEME_KEY = 'proxy-quest:theme';
  var SUN = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>';
  var MOON = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/></svg>';

  function currentTheme() {
    var forced = document.documentElement.getAttribute('data-theme');
    if (forced === 'light' || forced === 'dark') return forced;
    return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  }

  function initThemeToggle() {
    var bar = document.querySelector('.topbar__inner');
    if (!bar) return;
    var btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'theme-toggle';
    function render() {
      var dark = currentTheme() === 'dark';
      btn.innerHTML = dark ? SUN : MOON;
      var label = dark ? 'Switch to light mode' : 'Switch to dark mode';
      btn.setAttribute('aria-label', label);
      btn.title = label;
    }
    btn.addEventListener('click', function () {
      var next = currentTheme() === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-theme', next);
      try { window.localStorage.setItem(THEME_KEY, next); } catch (e) {}
      render();
    });
    if (window.matchMedia) {
      var mq = window.matchMedia('(prefers-color-scheme: dark)');
      if (mq.addEventListener) mq.addEventListener('change', render);
    }
    render();
    bar.appendChild(btn);
  }

  function init() {
    initThemeToggle();
    initCopyButtons();
    initHighlighting();
    initToc();
    initProgress();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
