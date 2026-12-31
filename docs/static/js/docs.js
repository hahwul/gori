(function () {
  // Only convert unambiguous key names and chords. Isolated letters, paths,
  // settings and fenced examples must keep their original code formatting.
  var namedKey = /^(Space|Enter|Esc|Tab|Backspace|Delete|Home|End|PgUp|PgDn|F(?:[1-9]|1[0-2])|[↑↓←→↵])$/;
  var chord = /^(?:(?:Ctrl|Shift|Alt|Cmd|Super)[+-])+(?:[A-Z0-9,.\[\]↑↓←→]|Tab|Enter|Space|Backspace|Delete|Esc)$/;
  document.querySelectorAll('.document-body code, .document-body kbd').forEach(function (node) {
    if (node.childElementCount) return;
    var text = node.textContent;
    var sequence = /^(?:Space|[a-zA-Z0-9])(?: → \S)+$/.test(text);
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
  document.querySelectorAll('.document-body table').forEach(function (table) {
    if (!table.tHead || table.tHead.rows.length !== 1 || table.tBodies.length !== 1) return;
    var headers = Array.from(table.tHead.rows[0].cells);
    var rows = Array.from(table.tBodies[0].rows);
    if (headers.length < 2 || headers.length > 4) return;
    if (rows.some(function (row) { return row.cells.length !== headers.length; })) return;
    if (!rows.some(function (row) { return row.lastElementChild.textContent.trim().length > 90; })) return;

    // Keep native table relationships available when CSS changes display.
    table.classList.add('prose-table');
    table.setAttribute('role', 'table');
    table.tHead.setAttribute('role', 'rowgroup');
    table.tHead.rows[0].setAttribute('role', 'row');
    table.tBodies[0].setAttribute('role', 'rowgroup');
    headers.forEach(function (header) { header.setAttribute('role', 'columnheader'); });
    rows.forEach(function (row) {
      row.setAttribute('role', 'row');
      Array.from(row.cells).forEach(function (cell, index) {
        cell.setAttribute('role', 'cell');
        cell.dataset.label = headers[index].textContent.trim();
      });
    });
  });

  // Only overflowing tables/code join the tab order, so keyboard readers can
  // scroll them without adding dozens of stops to a wide reference page.
  var scrollables = document.querySelectorAll('.document-body pre, .document-body table');
  function updateOverflow(element) {
    var overflow = element.scrollWidth > element.clientWidth;
    if (overflow) element.tabIndex = 0;
    else element.removeAttribute('tabindex');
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
  if ('ResizeObserver' in window) {
    var observer = new ResizeObserver(function (entries) {
      entries.forEach(function (entry) {
        updateOverflow(entry.target);
      });
    });
    scrollables.forEach(function (element) { observer.observe(element); });
  } else {
    scrollables.forEach(updateOverflow);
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
