(function () {
  var searchData = null;
  var pending = false;
  var activeIndex = -1;
  var activeRow = null;
  var overlay = document.getElementById('searchOverlay');
  var input = document.getElementById('searchInput');
  var resultsEl = document.getElementById('searchResults');

  // The header ships with the Apple shortcut.
  if (!/Mac|iPhone|iPad|iPod/.test(navigator.platform || "")) {
    var trigger = document.querySelector('.search-trigger');
    if (trigger) {
      trigger.title = trigger.title.replace('⌘K', 'Ctrl K');
      trigger.querySelector('kbd').textContent = 'Ctrl K';
    }
  }
  if (!overlay) return;
  var items = resultsEl.getElementsByClassName('search-result-item');
  var hint = overlay.querySelector('.search-hint');
  var error = document.getElementById('searchError');

  // One request covers all keystrokes while the index loads. A failed
  // request stays retryable and must never look like an empty index.
  async function loadSearchData() {
    if (pending || searchData) return;
    error.hidden = true;
    pending = true;
    try {
      var response = await fetch(resultsEl.dataset.index);
      if (!response.ok) throw new Error(response.status);
      var data = await response.json();
      if (!Array.isArray(data)) throw new Error('Invalid search index');
      var lang = document.documentElement.lang;
      var entries = [];
      var sections = Object.create(null);
      var titles = new Map();
      for (var item of data) {
        if (!item || (item.lang && item.lang !== lang) ||
            typeof item.title !== 'string' || typeof item.content !== 'string' ||
            typeof item.url !== 'string' || !item.url.startsWith('/') || item.url.startsWith('//')) continue;
        var section = sections[item.section] ||= resultsEl.getAttribute('data-' + item.section) || 'gori';
        var label = item.heading || item.title;
        var title = titles.get(item.title);
        if (title === undefined) {
          title = item.title.toLowerCase();
          titles.set(item.title, title);
        }
        var hash = item.heading ? item.url.indexOf('#') : -1;
        entries.push({
          url: item.url,
          page: hash < 0 ? item.url : item.url.slice(0, hash),
          heading: Boolean(item.heading),
          content: item.content,
          path: item.heading ? section + ' / ' + item.title : section,
          label: label,
          name: item.heading ? label.toLowerCase() : title,
          parent: item.heading ? title : '',
          text: item.content.toLowerCase(),
          score: -1
        });
      }
      searchData = entries;
    } catch (err) {
      error.hidden = false;
    } finally {
      pending = false;
    }
    if (overlay.open) search(input.value);
  }

  error.querySelector('button').addEventListener('click', function () {
    input.focus();
    loadSearchData();
  });

  window.openSearch = function () {
    input.value = '';
    search('');
    overlay.showModal();
    document.documentElement.classList.add('search-lock');
    loadSearchData();
  };

  window.closeSearch = function () {
    overlay.close();
    document.documentElement.classList.remove('search-lock');
  };

  overlay.addEventListener('cancel', function (event) {
    event.preventDefault();
    closeSearch();
  });
  document.addEventListener('keydown', function (e) {
    if (e.isComposing) return;
    var shortcut = (e.metaKey || e.ctrlKey) && e.key === 'k';
    if (!shortcut && !overlay.open) return;
    if (shortcut) {
      if (document.querySelector('.shot-viewer[open]')) return;
      e.preventDefault();
      if (overlay.open) closeSearch();
      else openSearch();
    } else if (overlay.open && e.key === 'Escape') {
      e.preventDefault();
      closeSearch();
    } else if (overlay.open && e.key === 'Tab') {
      // Keep Tab in the dialog even at the boundary with browser chrome.
      var controls = overlay.querySelectorAll('input, button, a[href]');
      var last;
      for (var i = controls.length - 1; i >= 0; i--) {
        if (controls[i].offsetHeight) { last = controls[i]; break; }
      }
      if ((e.shiftKey && e.target === input) || (!e.shiftKey && e.target === last)) {
        e.preventDefault();
        (e.shiftKey ? last : input).focus();
      }
    }
  });

  // Match the browser's text-node serialization. URLs pass through
  // encodeURI before being placed in a double-quoted attribute.
  var entities = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '\u00a0': '&nbsp;' };
  function escapeHtml(s) {
    return s.replace(/[&<>\u00a0]/g, function (ch) { return entities[ch]; });
  }

  function escapeRegExp(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  }

  function highlightMatch(text, re) {
    // Match before escaping, so terms cannot split HTML entities.
    var html = '', from = 0, match;
    while ((match = re.exec(text)) !== null) {
      html += escapeHtml(text.slice(from, match.index)) + '<mark>' + escapeHtml(match[0]) + '</mark>';
      from = re.lastIndex;
    }
    return html + escapeHtml(text.slice(from));
  }

  // A page title alone must not fill the results with all its children.
  // A heading or body can still match alongside words from the parent title.
  function scoreItem(item, ts) {
    var score = 0;
    var localMatch = false;
    for (var i = 0; i < ts.length; i++) {
      var term = ts[i];
      var ti = item.name.indexOf(term);
      if (ti >= 0) {
        score += (item.heading ? 1000 : 1100) - Math.min(ti, 100);
        if (ti === 0 || /[^a-z0-9]/.test(item.name.charAt(ti - 1))) score += 200;
        if (item.name === term) score += 400;
        localMatch = true;
      } else if (item.parent.includes(term)) {
        score += 150;
      } else {
        var ci = item.text.indexOf(term);
        if (ci < 0) return -1;
        score += 100 - Math.min(90, Math.floor(ci / 24));
        localMatch = true;
      }
    }
    return localMatch ? score : -1;
  }

  function getSnippet(item, ts) {
    var content = item.content;
    var lower = item.text;
    var idx = -1;
    var qlen = 0;
    for (var i = 0; i < ts.length; i++) {
      var found = lower.indexOf(ts[i]);
      if (found !== -1 && (idx === -1 || found < idx)) {
        idx = found;
        qlen = ts[i].length;
        if (idx === 0) break;
      }
    }
    if (idx === -1) idx = 0;
    var start = Math.max(0, idx - 60);
    var end = Math.min(content.length, idx + qlen + 100);
    var snippet = content.substring(start, end).replace(/\s+/g, ' ').trim();
    if (start > 0) snippet = '...' + snippet;
    if (end < content.length) snippet = snippet + '...';
    return snippet;
  }

  var rendered;
  function search(query) {
    var normalized = searchData && query.trim().toLowerCase();
    // Empty-result messages quote the original query, so only reuse hits.
    if (normalized && normalized === rendered) {
      resultsEl.scrollTop = 0;
      activeIndex = 0;
      updateActive();
      return;
    }
    rendered = null;
    activeRow = null;
    if (!normalized) {
      hint.hidden = true;
      if (resultsEl.firstChild) resultsEl.replaceChildren();
      activeIndex = -1;
      return;
    }
    var ts = normalized.split(/\s+/);
    var direct = new Set();
    var matches = [];
    for (var i = 0; i < searchData.length; i++) {
      var item = searchData[i];
      var score = scoreItem(item, ts);
      if (score < 0) continue;
      if (item.heading) direct.add(item.page);
      item.score = score;
      matches.push(item);
    }
    // The full page contains the section text too. Prefer a direct link
    // for a body hit, but retain matches on the page title itself.
    var results = [];
    for (var hit of matches) {
      if (results.length === 10 && hit.score <= results[9].score) continue;
      if (direct.has(hit.url) && !ts.some(function (term) { return hit.name.includes(term); })) continue;
      // Insert after ties to keep the index order of equally ranked hits.
      var at = results.length;
      while (at > 0 && results[at - 1].score < hit.score) {
        if (at < 10) results[at] = results[at - 1];
        at--;
      }
      results[at] = hit;
    }

    if (results.length === 0) {
      hint.hidden = true;
      var empty = document.createElement('div');
      empty.className = 'search-no-results';
      empty.setAttribute('role', 'status');
      empty.textContent = resultsEl.dataset.empty.replace('{query}', function () { return query; });
      resultsEl.replaceChildren(empty);
      activeIndex = -1;
      return;
    }

    var pattern = new RegExp(ts.map(escapeRegExp).join('|'), 'gi');
    var html = '';
    for (var j = 0; j < results.length; j++) {
      var r = results[j];
      var snippet = getSnippet(r, ts);
      html += '<a class="search-result-item" href="' + escapeHtml(encodeURI(r.url)) + '" data-index="' + j + '">'
        + '<div class="search-path">' + escapeHtml(r.path) + '</div>'
        + '<div class="search-result-title">' + highlightMatch(r.label, pattern) + '</div>'
        + '<div class="search-result-snippet">' + highlightMatch(snippet, pattern) + '</div>'
        + '</a>';
    }
    rendered = normalized;
    if (hint.hidden) hint.hidden = false;
    resultsEl.innerHTML = html;
    resultsEl.scrollTop = 0;
    activeIndex = 0;
    updateActive();
  }

  resultsEl.addEventListener('focusin', function (event) {
    if (!event.target.matches('.search-result-item')) return;
    activeIndex = Number(event.target.dataset.index);
    updateActive();
  });

  // A same-page fragment does not unload the page or dismiss the dialog.
  resultsEl.addEventListener('click', function (event) {
    if (event.target.closest('a') && !event.ctrlKey && !event.metaKey && !event.shiftKey) closeSearch();
  });

  function updateActive() {
    var row = items[activeIndex];
    if (row === activeRow) return;
    if (activeRow) activeRow.classList.remove('active');
    activeRow = row;
    if (row) {
      row.classList.add('active');
      row.scrollIntoView({ block: 'nearest' });
    }
  }

  if (input) {
    input.addEventListener('input', function () {
      search(input.value);
    });

    input.addEventListener('keydown', function (e) {
      if (e.isComposing) return;
      if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp' && e.key !== 'Enter') return;
      var count = items.length;
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        if (!count) return;
        activeIndex = (activeIndex + 1) % count;
        updateActive();
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        if (!count) return;
        activeIndex = activeIndex <= 0 ? count - 1 : activeIndex - 1;
        updateActive();
      } else if (e.key === 'Enter') {
        e.preventDefault();
        if (count) items[activeIndex].click();
      }
    });
  }

  /* The home page's WebSite SearchAction (JSON-LD) advertises /?q=…, so a
     query in the URL opens the overlay already searching it. */
  var q = new URLSearchParams(window.location.search).get('q');
  if (q && overlay && input) {
    openSearch();
    input.value = q;
    search(q);
  }
})();
