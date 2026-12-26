// The page. It shows what the server sends (GET /api/state) and passes on two things only: the name of an action from the
// server's list, and a line the person typed. It decides nothing: every word, order, tone and button comes in the answer.
'use strict';
(function () {
  var S = null;            // the last answer
  var screen = null;       // the screen in front
  var lastState = null;    // to follow the state's own screen when the state changes
  var lastTimed = 0;       // when the desktop screen last asked for a timed read
  var placed = null;       // the question that has been brought into view
  var home = null;         // where the question's box stands when no button of this screen asked
  var sig = {};            // what each part of the page last drew, so a part is rebuilt only when it changed
  var glyph = { check: '\u2713', cross: '\u2715', warn: '!', ask: '?', dot: '\u2192', ring: '', spin: '' };

  function $(id) { return document.getElementById(id); }
  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) { e.className = cls; }
    if (text !== undefined && text !== null) { e.textContent = String(text); }
    return e;
  }
  function badge(tone, word) {
    var t = (S.tones && S.tones[tone]) || { icon: 'dot', word: '' };
    var b = el('span', 'badge t-' + tone);
    var i = el('span', 'icon ' + t.icon, glyph[t.icon] || '');
    i.setAttribute('aria-hidden', 'true');
    b.appendChild(i);
    b.appendChild(el('span', '', word === undefined || word === null || word === '' ? t.word : word));
    return b;
  }
  function button(label, cls, onClick, disabled) {
    var b = el('button', cls, label);
    b.type = 'button';
    if (disabled) { b.setAttribute('aria-disabled', 'true'); }
    b.addEventListener('click', function () { if (b.getAttribute('aria-disabled') !== 'true') { onClick(); } });
    return b;
  }
  function forAction(b, action) {
    // The button that started what is running now looks pressed, and the question of that action comes up beside it.
    if (!action) { return b; }
    b.setAttribute('data-action', action);
    if (S.running && S.running.action === action) { b.classList.add('pressed'); }
    return b;
  }
  function changed(part, value) {
    var s = JSON.stringify(value === undefined ? null : value);
    if (sig[part] === s) { return false; }
    sig[part] = s;
    return true;
  }
  function flash(text) {
    var f = $('flash');
    f.textContent = text || '';
    f.hidden = !text;
  }

  function api(path, body) {
    var init = body === undefined ? { credentials: 'same-origin' } : { method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) };
    return fetch(path, init).then(function (r) {
      return r.text().then(function (text) {
        var json = null;
        try { json = JSON.parse(text); } catch (e) { json = null; }
        return { status: r.status, json: json, text: text };
      });
    });
  }
  function post(path, body) {
    flash('');
    return api(path, body).then(function (r) {
      if (!(r.json && r.json.ok)) { flash(r.json && r.json.message ? r.json.message : r.text); }
      return refresh();
    }).catch(function () { return refresh(); });
  }
  function run(action) { return post('/api/run', { action: action }); }
  function go(id) { screen = id; sig.screen = null; sig.nav = null; draw(); $('screen').focus(); }
  function act(b) { if (b.action) { run(b.action); } else if (b.screen) { go(b.screen); } }

  function drawTop() {
    document.title = S.title;
    var banner = $('banner');
    banner.textContent = S.banner;
    banner.hidden = !S.banner;
    var account = $('account');
    account.textContent = S.account.line;
    account.className = 'account' + (S.account.tone ? ' t-' + S.account.tone : '');
    $('sub').textContent = S.running ? S.running.title + ' \u00b7 ' + S.running.time : S.note;
    if (!changed('top', [S.state, S.sentence, S.tone, S.button, S.running && S.running.action])) { return; }
    var tone = $('tone');
    tone.replaceWith(Object.assign(badge(S.tone), { id: 'tone' }));
    $('sentence').textContent = S.sentence;
    var wrap = $('mainwrap');
    wrap.replaceChildren();
    if (S.button) { var b = button(S.button.label, 'primary big', function () { act(S.button); }); b.id = 'main'; wrap.appendChild(forAction(b, S.button.action)); }
  }

  function drawUpdate() {
    // The line about a new version and its one button: both from the server (data/ui.json update); the page decides nothing.
    var u = $('update');
    if (!changed('update', S.update)) { return; }
    u.replaceChildren();
    u.hidden = !S.update;
    if (!S.update) { return; }
    u.appendChild(el('span', '', S.update.line + ' '));
    var b = button(S.update.button, '', function () { post('/api/release', {}); });
    b.id = 'release';
    u.appendChild(b);
  }

  function drawTools() {
    // The line about missing programs, what would be fetched, and its one button: all from the server (data/ui.json tools).
    var t = $('tools');
    if (!changed('tools', S.tools)) { return; }
    t.replaceChildren();
    t.hidden = !S.tools;
    if (!S.tools) { return; }
    t.appendChild(el('span', '', S.tools.line + ' '));
    if (S.tools.button) { var b = button(S.tools.button.label, '', function () { act(S.tools.button); }); b.id = 'gettools'; t.appendChild(forAction(b, S.tools.button.action)); }
    S.tools.items.forEach(function (line) { t.appendChild(el('p', '', line)); });
    if (S.tools.note) { t.appendChild(el('p', '', S.tools.note)); }
  }

  function drawProblem() {
    var p = $('problem');
    if (!changed('problem', S.problem)) { return; }
    p.replaceChildren();
    p.hidden = !S.problem;
    if (!S.problem) { return; }
    p.appendChild(el('h2', '', S.problem.message));
    if (S.problem.next) { p.appendChild(el('p', '', S.problem.next)); }
    if (S.problem.name) { p.appendChild(el('p', 'name', S.problem.name)); }
    if (!S.problem.known) { p.appendChild(el('p', 'soft', S.texts.see_log)); }
  }

  function drawConfirm() {
    var c = $('confirm');
    if (!changed('confirm', S.confirm)) { return; }
    c.replaceChildren();
    c.hidden = !S.confirm;
    if (!S.confirm) { return; }
    var t = S.texts.confirm;
    c.appendChild(el('h2', '', t.title));
    S.confirm.about.forEach(function (line) { c.appendChild(el('p', '', line)); });
    var row = el('div', 'row');
    if (S.confirm.button) {
      row.appendChild(button(S.confirm.button, 'primary', function () { post('/api/confirm', {}); }));
    } else {
      c.appendChild(el('p', '', t.type_line));
      c.appendChild(el('div', 'words', S.confirm.words));
      var input = el('input');
      input.type = 'text'; input.id = 'typed'; input.autocomplete = 'off'; input.spellcheck = false;
      input.setAttribute('aria-label', t.type_line);
      var send = function () { post('/api/typed', { line: input.value }); };
      input.addEventListener('keydown', function (e) { if (e.key === 'Enter') { send(); } });
      row.appendChild(input);
      row.appendChild(button(t.send, 'primary', send));
    }
    row.appendChild(button(S.confirm.no, '', function () { post('/api/typed', { line: '' }); }));
    c.appendChild(row);
  }
  function placeConfirm() {
    // The question stands at the button that was pressed, or under the top when that button is not on this screen, and it is
    // brought into view once, with the focus on its answer.
    var c = $('confirm');
    if (!S.confirm) { if (c.parentNode !== home.parentNode) { home.after(c); } return; }
    var b = $('screen').querySelector('.pressed');
    var row = b ? b.closest('.row') || b.closest('.list') : null;
    var there = row || home;
    if (there.nextElementSibling !== c) { there.after(c); placed = null; }
    if (placed === S.confirm.name) { return; }
    placed = S.confirm.name;
    var first = c.querySelector('input, button');
    if (first) { first.focus({ preventScroll: true }); }
    c.scrollIntoView({ block: 'center' });
  }

  function drawNav() {
    if (!changed('nav', [S.screens, screen])) { return; }
    var nav = $('nav');
    nav.replaceChildren();
    S.screens.forEach(function (s, i) {
      var b = button('', '', function () { go(s.id); });
      b.appendChild(el('span', 'num', (i + 1) + '.'));
      b.appendChild(el('span', '', ' ' + s.title));
      if (s.id === screen) { b.setAttribute('aria-current', 'page'); }
      nav.appendChild(b);
    });
  }

  function list(rows) {
    var ul = el('ul', 'list');
    rows.forEach(function (r) {
      var li = el('li');
      li.appendChild(el('span', 'label', r.label));
      li.appendChild(r.tone ? badge(r.tone, r.word) : el('span', '', r.word));
      var detail = el('span', 'detail', r.button ? '' : r.detail || '');
      if (r.button) { detail.appendChild(button(r.button.label, '', function () { act(r.button); }, !!S.running)); forAction(detail.lastChild, r.button.action); }
      li.appendChild(detail);
      ul.appendChild(li);
    });
    return ul;
  }

  function planTop(m) {
    if (S.plan.warning) { m.appendChild(el('p', 'count lost', S.plan.warning)); }
    if (S.plan.line) { m.appendChild(el('p', 'count', S.plan.line)); }
    (S.plan.notes || []).forEach(function (line) { m.appendChild(el('p', '', line)); });
  }

  function buildView(m, b) {
    m.appendChild(el('p', 'count', b.count));
    if (b.kind === 'build' && b.total > 0) {
      var bar = el('div', 'bar');
      bar.appendChild(el('div', 'w' + (5 * Math.round(20 * b.done / b.total))));
      m.appendChild(bar);
    }
    m.appendChild(el('p', 'now', b.now));
    m.appendChild(list(b.items.map(function (i) { return { label: i.name, tone: i.tone, word: i.word, detail: i.time }; })));
  }

  var screens = {
    signin: function (m, t) {
      m.appendChild(el('p', '', t.signin.about));
      var p = el('p', 'row');
      p.appendChild(badge(S.signin.tone));
      p.appendChild(el('span', '', S.signin.text));
      m.appendChild(p);
      var row = el('div', 'row');
      row.appendChild(button(t.signin.button, S.signin.state === 'in' ? '' : 'primary', function () { run('signin'); }, !!S.running)); forAction(row.lastChild, 'signin');
      if (S.signin.state === 'in' || S.signin.state === 'wrong') { row.appendChild(button(t.signin.signout, '', function () { run('signout'); }, !!S.running || !!S.signin.shared)); forAction(row.lastChild, 'signout'); }
      m.appendChild(row);
      if (S.signin.shared) { m.appendChild(el('p', 'soft', S.signin.shared)); }
    },
    plan: function (m, t) {
      m.appendChild(el('p', '', t.plan.about));
      if (S.plan.made) {
        planTop(m);
        m.appendChild(list(S.plan.named.length ? S.plan.named : S.plan.groups.map(function (g) { return { label: g.label, tone: null, word: String(g.count), detail: '' }; })));
        if (S.plan.removals.length) {
          m.appendChild(el('h3', '', t.plan.removals_title));
          m.appendChild(list(S.plan.removals));
        }
      } else { m.appendChild(el('p', 'soft', t.plan.none_yet)); }
      var row = el('div', 'row');
      if (S.plan.made && S.plan.total > 0) { row.appendChild(button(S.plan.build_label, S.plan.desktop_lost ? '' : 'primary', function () { run('apply'); }, !S.can_build)); forAction(row.lastChild, 'apply'); }
      row.appendChild(button(S.plan.made ? t.plan.again : t.plan.button, S.plan.made ? '' : 'primary', function () { run('plan'); }, !!S.running)); forAction(row.lastChild, 'plan');
      m.appendChild(row);
      m.appendChild(el('h3', '', t.plan.settings_title));
      m.appendChild(list(S.plan.settings.map(function (s) { return { label: s.label, tone: null, word: s.value, detail: '' }; })));
      m.appendChild(el('p', 'soft', t.plan.settings_note));
    },
    build: function (m, t) {
      m.appendChild(el('p', '', t.build.about));
      if (S.build && S.build.kind === 'build') { buildView(m, S.build); return; }
      if (S.plan.made && S.plan.total > 0) {
        planTop(m);
        var row = el('div', 'row');
        row.appendChild(button(S.plan.build_label, S.plan.desktop_lost ? '' : 'primary', function () { run('apply'); }, !S.can_build));
        forAction(row.lastChild, 'apply');
        m.appendChild(row);
        return;
      }
      m.appendChild(el('p', 'soft', t.build.need_plan));
      var r = el('div', 'row');
      r.appendChild(button(t.plan.button, '', function () { go('plan'); }));
      m.appendChild(r);
    },
    check: function (m, t) {
      m.appendChild(el('p', '', t.check.about));
      if (S.check) {
        if (S.check.mode_line) { m.appendChild(el('p', '', S.check.mode_line)); }
        m.appendChild(list(S.check.rows.map(function (r) { return { label: r.label, tone: r.tone, word: r.word, detail: r.line }; })));
      } else { m.appendChild(el('p', 'soft', t.check.none_yet)); }
      var row = el('div', 'row');
      row.appendChild(button(t.check.button, S.check ? '' : 'primary', function () { run('readback'); }, !!S.running || !S.built)); forAction(row.lastChild, 'readback');
      m.appendChild(row);
    },
    desktop: function (m, t) {
      var d = t.desktop;
      m.appendChild(el('p', '', d.about));
      if (!S.built) { m.appendChild(el('p', 'soft', d.nothing_line)); return; }
      if (S.notice) { m.appendChild(el('p', 'notice', S.notice)); }
      var card = S.desktop;
      var ready = !!(card && card.ready);
      var row = el('div', 'row');
      var connect = button(card ? card.power.connect : d.connect, 'primary', function () { run('connect'); }, !ready || !!S.running);
      connect.id = 'connect';
      row.appendChild(forAction(connect, 'connect'));
      row.appendChild(button(d.connect_web, 'quiet', function () { run('connect-web'); }, !ready || !!S.running)); forAction(row.lastChild, 'connect-web');
      if (card && card.power.stop) { row.appendChild(button(d.stop, '', function () { run('stop'); }, !!S.running)); forAction(row.lastChild, 'stop'); }
      row.appendChild(button(d.refresh, '', function () { run('status'); }, !!S.running)); forAction(row.lastChild, 'status');
      var checked = el('span', 'soft', S.checked); checked.id = 'checked'; row.appendChild(checked);
      m.appendChild(row);
      if (d.opens_as) { m.appendChild(el('p', 'soft', d.opens_as)); }
      if (!card) { m.appendChild(el('p', 'soft', d.none_yet)); return; }
      if (card.power.stop) { m.appendChild(el('p', 'soft', d.stop_about)); }
      if (!ready && card.reasons.length) {
        m.appendChild(el('h3', '', d.not_ready_title));
        card.reasons.forEach(function (r) { m.appendChild(el('p', '', r)); });
      }
      m.appendChild(list(card.rows.map(function (r) {
        var none = r.tone === 'unknown';
        return { label: r.label, tone: r.tone, word: none ? d.no_evidence_word : r.text, detail: none ? r.reason : r.when, button: r.button };
      })));
      m.appendChild(el('p', 'soft', d.device_rules_note));
    },
    remove: function (m, t) {
      m.appendChild(el('p', '', S.remove.about));
      m.appendChild(el('p', 'soft', t.remove.after_line));
      if (!S.built && !(S.build && S.build.kind === 'remove')) { m.appendChild(el('p', 'soft', t.remove.nothing_line)); }
      if (S.built) {
        var row = el('div', 'row');
        row.appendChild(button(t.remove.button, '', function () { run('undo'); }, !!S.running)); forAction(row.lastChild, 'undo');
        m.appendChild(row);
      }
      if (S.build && S.build.kind === 'remove') { buildView(m, S.build); }
      if (S.remove.verify) {
        m.appendChild(el('h3', '', t.remove.verify_title));
        var p = el('p', 'row');
        p.appendChild(badge(S.remove.verify.ok ? 'ok' : 'problem'));
        p.appendChild(el('span', '', S.remove.verify.text));
        m.appendChild(p);
      }
    }
  };

  function drawScreen() {
    var view = { screen: screen, signin: S.signin, plan: S.plan, build: S.build, check: S.check, desktop: S.desktop, remove: S.remove, built: S.built, can: S.can_build, running: S.running ? S.running.action : null, notice: S.notice };
    if (!changed('screen', view)) { if ($('checked')) { $('checked').textContent = S.checked; } return; }
    var m = $('screen');
    var hadFocus = m.contains(document.activeElement) ? document.activeElement.textContent : null;
    if (m.contains($('confirm'))) { home.after($('confirm')); placed = null; }
    m.replaceChildren();
    var title = S.screens.filter(function (s) { return s.id === screen; })[0];
    m.appendChild(el('h2', '', title ? title.title : ''));
    screens[screen](m, S.texts);
    if (hadFocus !== null) {
      var again = Array.prototype.filter.call(m.querySelectorAll('button'), function (b) { return b.textContent === hadFocus; })[0];
      if (again) { again.focus(); }
    }
  }

  function drawLog() {
    $('logsummary').textContent = S.texts.log.show;
    $('logcaution').textContent = S.texts.log.caution;
    if (!$('logcopy').textContent) { $('logcopy').textContent = S.texts.log.copy; }
    if (!$('log').open) { return; }
    api('/api/log').then(function (r) {
      if (!(r.json && r.json.lines)) { return; }
      showLog(r.json.lines.length ? r.json.lines.join('\n') : S.texts.log.empty);
    });
  }
  function showLog(text) {
    // Nothing new: nothing is touched. New lines are added below the ones that stand, so a marked text stays marked. The box
    // follows the end only while the person is at the end.
    var box = $('logtext');
    var old = box.textContent;
    if (text === old) { return; }
    var atEnd = !old || box.scrollHeight - box.scrollTop - box.clientHeight < 12;
    var top = box.scrollTop;
    if (old && text.indexOf(old) === 0) { box.appendChild(document.createTextNode(text.slice(old.length))); } else { box.textContent = text; }
    box.scrollTop = atEnd ? box.scrollHeight : top;
  }
  function copyLog() {
    var box = $('logtext');
    var say = function () {
      $('logcopy').textContent = S.texts.log.copied;
      setTimeout(function () { $('logcopy').textContent = S.texts.log.copy; }, 2000);
    };
    var byHand = function () {
      var range = document.createRange(); range.selectNodeContents(box);
      var marked = window.getSelection(); marked.removeAllRanges(); marked.addRange(range);
      if (document.execCommand('copy')) { say(); }
    };
    if (navigator.clipboard) { navigator.clipboard.writeText(box.textContent).then(say, byHand); } else { byHand(); }
  }

  function draw() {
    if (!S) { return; }
    // The page follows the state's own screen when it first opens and when something starts running; otherwise the person
    // stays on the screen they chose, and the main button says where to go next.
    if (S.state !== lastState) { if (S.screen && (lastState === null || S.running)) { screen = S.screen; } lastState = S.state; }
    if (!screen) { screen = S.screen || S.screens[0].id; }
    drawTop(); drawUpdate(); drawTools(); drawProblem(); drawConfirm(); drawNav(); drawScreen(); placeConfirm(); drawLog();
    // Which copy of Stamp this is: the server's line (data/ui.json footer); the page decides nothing.
    $('version').textContent = S.version || '';
  }

  function timedRead() {
    // The desktop's status is read when its screen opens and then every read_seconds (the server says how many) while that
    // screen is in front. The first read of all, on any screen, also says who is signed in.
    if (!S || S.running || document.visibilityState !== 'visible') { return; }
    if (!S.read_first && (screen !== 'desktop' || !S.built)) { return; }
    if (Date.now() - lastTimed < (S.desktop ? 1000 * S.read_seconds : 5000)) { return; }
    lastTimed = Date.now();
    api('/api/run', { action: 'status-timed' });
  }
  function cameToFront() {
    // Back at the window: the desktop has perhaps just been closed or shut down, so its status is read at once.
    if (!S || S.running || !S.built || document.visibilityState !== 'visible' || Date.now() - lastTimed < 5000) { return; }
    lastTimed = Date.now();
    api('/api/run', { action: 'status-front' });
  }

  function refresh() {
    return api('/api/state').then(function (r) {
      if (r.status === 200 && r.json) { S = r.json; draw(); timedRead(); }
      else { flash(r.text); }
    }).catch(function () { /* the server is gone; the page stays as it was */ });
  }

  home = document.createElement('span'); home.hidden = true; $('confirm').before(home);
  window.addEventListener('focus', cameToFront);
  document.addEventListener('visibilitychange', cameToFront);
  $('logcopy').addEventListener('click', copyLog);
  $('log').addEventListener('toggle', function () { if (S) { drawLog(); } });
  refresh();
  setInterval(refresh, 1000);
})();
