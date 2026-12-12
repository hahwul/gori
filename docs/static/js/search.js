(function () {
  var searchData = null;
  var pending = false;
  var activeIndex = -1;
  var overlay = document.getElementById('searchOverlay');
  var input = document.getElementById('searchInput');
  var resultsEl = document.getElementById('searchResults');

  if (!overlay) return;
  var hint = overlay.querySelector('.search-hint');
  var error = document.getElementById('searchError');

  // One request covers all keystrokes while the index loads. A failed
  // request stays retryable and must never look like an empty index.
  async function loadSearchData() {
    if (pending || searchData) return;
    error.hidden = true;
    pending = true;
    var link = document.querySelector('link[rel="stylesheet"][href*="/css/"]');
    var path = link ? new URL(link.href, document.baseURI).pathname : '/css/';
    try {
      var response = await fetch(path.substring(0, path.indexOf('/css/')) + '/search.json');
      if (!response.ok) throw new Error(response.status);
      var data = await response.json();
      if (!Array.isArray(data)) throw new Error('Invalid search index');
      searchData = data;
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
    if ((e.metaKey || e.ctrlKey) && e.key === 'k') {
      e.preventDefault();
      if (overlay.open) closeSearch();
      else openSearch();
    } else if (overlay.open && e.key === 'Escape') {
      e.preventDefault();
      closeSearch();
    } else if (overlay.open && e.key === 'Tab') {
      // Keep Tab in the dialog even at the boundary with browser chrome.
      var controls = overlay.querySelectorAll('input, button, a[href]');
      var last = Array.from(controls).filter(function (el) { return el.offsetHeight; }).pop();
      if ((e.shiftKey && e.target === input) || (!e.shiftKey && e.target === last)) {
        e.preventDefault();
        (e.shiftKey ? last : input).focus();
      }
    }
  });

  function escapeHtml(s) {
    var d = document.createElement('div');
    d.textContent = s;
    return d.innerHTML;
  }

  function escapeRegExp(s) {
    return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  }

  function terms(query) {
    return query.trim().toLowerCase().split(/\s+/).filter(Boolean);
  }

  function highlightMatch(text, query) {
    var ts = terms(query);
    if (!ts.length) return escapeHtml(text);
    var re = new RegExp('(' + ts.map(escapeRegExp).join('|') + ')', 'gi');
    /* Split the raw text, not the escaped HTML, so a term like "amp" or "lt"
       never lands inside an entity and breaks it. Odd parts are the matches. */
    return text.split(re).map(function (part, i) {
      return i % 2 ? '<mark>' + escapeHtml(part) + '</mark>' : escapeHtml(part);
    }).join('');
  }

  /* Rank a page for the query, or return -1 when some term is missing.
     Title hits always dominate content hits; within each band an earlier
     match ranks higher. Word-start title matches get an extra nudge so
     "install" puts "Installation" first, not last. */
  function scoreItem(item, ts) {
    var title = item.title.toLowerCase();
    var content = item.content.toLowerCase();
    var score = 0;
    for (var i = 0; i < ts.length; i++) {
      var t = ts[i];
      var ti = title.indexOf(t);
      var ci = content.indexOf(t);
      if (ti === -1 && ci === -1) return -1;
      if (ti !== -1) {
        score += 1000 - Math.min(ti, 100);
        if (ti === 0 || /[^a-z0-9]/.test(title.charAt(ti - 1))) score += 200;
        if (title === t) score += 400;
      } else {
        score += 100 - Math.min(90, Math.floor(ci / 24));
      }
    }
    return score;
  }

  function getSnippet(content, ts) {
    var lower = content.toLowerCase();
    var idx = -1;
    for (var i = 0; i < ts.length; i++) {
      var found = lower.indexOf(ts[i]);
      if (found !== -1 && (idx === -1 || found < idx)) idx = found;
    }
    var qlen = idx === -1 ? 0 : ts[0].length;
    if (idx === -1) idx = 0;
    var start = Math.max(0, idx - 60);
    var end = Math.min(content.length, idx + qlen + 100);
    var snippet = content.substring(start, end).replace(/\s+/g, ' ').trim();
    if (start > 0) snippet = '...' + snippet;
    if (end < content.length) snippet = snippet + '...';
    return snippet;
  }

  function search(query) {
    hint.hidden = true;
    var ts = terms(query);
    if (!searchData || !ts.length) {
      resultsEl.innerHTML = '';
      activeIndex = -1;
      return;
    }
    var pageLang = document.documentElement.lang || '';
    var results = [];
    for (var i = 0; i < searchData.length; i++) {
      var item = searchData[i];
      if (pageLang && item.lang && item.lang !== pageLang) continue;
      var score = scoreItem(item, ts);
      if (score >= 0) results.push({ item: item, score: score });
    }
    results.sort(function (a, b) { return b.score - a.score; });
    results = results.slice(0, 10);

    if (results.length === 0) {
      var empty = document.createElement('div');
      empty.className = 'search-no-results';
      empty.setAttribute('role', 'status');
      empty.textContent = resultsEl.dataset.empty.replace('{query}', function () { return query; });
      resultsEl.replaceChildren(empty);
      activeIndex = -1;
      return;
    }

    var html = '';
    for (var j = 0; j < results.length; j++) {
      var r = results[j].item;
      var snippet = getSnippet(r.content, ts);
      html += '<a class="search-result-item" href="' + encodeURI(r.url) + '" data-index="' + j + '">'
        + '<div class="search-result-title">' + highlightMatch(r.title, query) + '</div>'
        + '<div class="search-result-snippet">' + highlightMatch(snippet, query) + '</div>'
        + '</a>';
    }
    hint.hidden = false;
    resultsEl.innerHTML = html;
    activeIndex = -1;
  }

  function updateActive() {
    var items = resultsEl.querySelectorAll('.search-result-item');
    for (var i = 0; i < items.length; i++) {
      items[i].classList.toggle('active', i === activeIndex);
    }
    if (activeIndex >= 0 && items[activeIndex]) {
      items[activeIndex].scrollIntoView({ block: 'nearest' });
    }
  }

  if (input) {
    input.addEventListener('input', function () {
      search(input.value);
    });

    input.addEventListener('keydown', function (e) {
      if (e.isComposing) return;
      var items = resultsEl.querySelectorAll('.search-result-item');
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
        if (activeIndex >= 0 && items[activeIndex]) {
          window.location.href = items[activeIndex].href;
        } else if (items.length > 0) {
          window.location.href = items[0].href;
        }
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
