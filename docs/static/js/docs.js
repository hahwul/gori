(function () {
  var article = document.querySelector('.document-body');
  if (!article) return;
  // Only convert unambiguous key names and chords. Isolated letters, paths,
  // settings and fenced examples must keep their original code formatting.
  var namedKey = /^(Space|Enter|Esc|Tab|Backspace|Delete|Home|End|PgUp|PgDn|F(?:[1-9]|1[0-2])|[↑↓←→↵])$/;
  var chord = /^(?:(?:Ctrl|Shift|Alt|Cmd|Super)[+-])+(?:[A-Z0-9,.\[\]↑↓←→]|Tab|Enter|Space|Backspace|Delete|Esc)$/;
  article.querySelectorAll('code, kbd').forEach(function (node) {
    if (node.childElementCount || node.parentElement.tagName === 'PRE') return;
    var text = node.textContent;
    var sequence = text.includes(' → ') && /^(?:Space|[a-zA-Z0-9])(?: → \S)+$/.test(text);
    if (!namedKey.test(text) && !chord.test(text) && !sequence) return;
    if (node.closest('pre, h2, h3')) return;
    var keys = document.createElement('span');
    keys.className = 'key-input';
    var parts = sequence ? text.split(' → ') : text.split(/[+-]/);
    parts.forEach(function (part, i) {
      if (i) keys.append(sequence ? ' → ' : ' + ');
      var key = document.createElement('kbd');
      key.textContent = part;
      keys.appendChild(key);
    });
    node.replaceWith(keys);
  });

  // Stack simple tables with a prose column. Short lookup tables and
  // wider comparison matrices keep their horizontal layout.
  var scrollables = article.querySelectorAll('pre, table');
  scrollables.forEach(function (table) {
    if (table.tagName !== 'TABLE') return;
    if (!table.tHead || table.tHead.rows.length !== 1 || table.tBodies.length !== 1) return;
    var headers = table.tHead.rows[0].cells;
    if (headers.length < 2 || headers.length > 4) return;
    var rows = table.tBodies[0].rows, prose = false;
    for (var row of rows) {
      if (row.cells.length !== headers.length) return;
      if (!prose && row.lastElementChild.textContent.trim().length > 90) prose = true;
    }
    if (!prose) return;

    // Keep native table relationships available when CSS changes display.
    table.classList.add('prose-table');
    table.setAttribute('role', 'table');
    table.tHead.setAttribute('role', 'rowgroup');
    table.tHead.rows[0].setAttribute('role', 'row');
    table.tBodies[0].setAttribute('role', 'rowgroup');
    var labels = Array.from(headers, function (header) {
      header.setAttribute('role', 'columnheader');
      return header.textContent.trim();
    });
    for (row of rows) {
      row.setAttribute('role', 'row');
      var column = 0;
      for (var cell of row.cells) {
        cell.setAttribute('role', 'cell');
        cell.dataset.label = labels[column++];
      }
    }
  });

  // Only overflowing tables/code join the tab order, so keyboard readers can
  // scroll them without adding dozens of stops to a wide reference page.
  function overflowing(element) {
    return element.scrollWidth > element.clientWidth;
  }
  function updateOverflow(element, overflow) {
    if (overflow) {
      if (element.getAttribute('tabindex') !== '0') element.tabIndex = 0;
    } else if (element.hasAttribute('tabindex')) {
      element.removeAttribute('tabindex');
    }
    if (element.tagName !== 'TABLE') return;
    var hint = element.previousElementSibling;
    if (hint && hint.classList.contains('table-scroll-hint')) {
      if (!overflow) hint.remove();
    } else if (overflow) {
      hint = document.createElement('span');
      hint.className = 'table-scroll-hint';
      hint.textContent = document.body.dataset.tableScroll;
      element.before(hint);
    }
  }
  if (scrollables.length && 'ResizeObserver' in window) {
    var observer = new ResizeObserver(function (entries) {
      var flags = entries.map(function (entry) { return overflowing(entry.target); });
      entries.forEach(function (entry, i) {
        updateOverflow(entry.target, flags[i]);
      });
    });
    scrollables.forEach(function (element) { observer.observe(element); });
  } else if (scrollables.length) {
    var flags = Array.from(scrollables, overflowing);
    scrollables.forEach(function (element, i) { updateOverflow(element, flags[i]); });
  }
  var navigation = document.querySelector('.docs-navigation');
  if (!navigation) return;
  var mobile = window.matchMedia('(max-width: 860px)');
  function syncNavigation() { navigation.open = !mobile.matches; }
  syncNavigation();
  navigation.dataset.ready = "true";
  mobile.addEventListener('change', syncNavigation);
  navigation.addEventListener('keydown', function (event) {
    if (event.key === 'Escape' && mobile.matches && navigation.open) {
      navigation.open = false;
      navigation.querySelector('summary').focus();
    }
  });
})();
