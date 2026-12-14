(function () {
  var rail = document.getElementById('tocRail');
  var main = document.getElementById('main');
  if (!rail || !main) return;
  var heads = Array.prototype.slice.call(main.querySelectorAll('h2[id], h3[id]'));
  var placeholder = main.querySelector('.toc-placeholder');
  var title = rail.dataset.title || 'On this page';
  var links = {};
  var disclosure = document.createElement('details');
  disclosure.className = 'toc-disclosure';
  var summary = document.createElement('summary');
  summary.className = 'toc-title';
  summary.textContent = title;
  var currentLabel = document.createElement('span');
  currentLabel.className = 'toc-current';
  summary.appendChild(currentLabel);
  disclosure.appendChild(summary);
  var nav = document.createElement('nav');
  nav.setAttribute('aria-label', title);
  var list = document.createElement('ul');
  var sub = null;

  heads.forEach(function (heading) {
    var item = document.createElement('li');
    var link = document.createElement('a');
    link.href = '#' + heading.id;
    link.textContent = heading.textContent;
    link.dataset.target = heading.id;
    links[heading.id] = link;
    item.appendChild(link);
    if (heading.tagName === 'H3' && list.lastElementChild) {
      if (!sub) {
        sub = document.createElement('ul');
        list.lastElementChild.appendChild(sub);
      }
      sub.appendChild(item);
    } else {
      list.appendChild(item);
      sub = null;
    }
    var anchor = document.createElement('a');
    anchor.className = 'h-anchor';
    anchor.href = '#' + heading.id;
    anchor.setAttribute('aria-label', heading.textContent);
    anchor.textContent = '#';
    heading.appendChild(anchor);
  });
  if (heads.length < 2) { rail.remove(); if (placeholder) placeholder.remove(); return; }
  nav.appendChild(list);
  disclosure.appendChild(nav);
  rail.appendChild(disclosure);

  // A desktop rail becomes an in-page disclosure on smaller screens.
  // Its content and links remain the same when the viewport changes.
  var marker = document.createComment('table of contents');
  rail.before(marker);
  var compact = window.matchMedia('(max-width: 1199px)');
  function placeContents() {
    if (compact.matches) {
      var heading = main.querySelector('.document-heading');
      if (placeholder) placeholder.after(rail);
      else if (heading) heading.after(rail);
    } else {
      marker.after(rail);
    }
    if (placeholder) placeholder.hidden = true;
    disclosure.open = !compact.matches;
    placeBar();
  }
  placeContents();
  compact.addEventListener('change', placeContents);

  var active = null;
  // The gold marker on the rail is the list's own ::before, placed from here
  // through two custom properties so it glides between entries instead of
  // jumping; the stylesheet owns the look and the transition.
  function placeBar() {
    var link = links[active];
    if (!link || !link.offsetHeight) return;
    list.style.setProperty('--toc-y', link.offsetTop + 'px');
    list.style.setProperty('--toc-h', link.offsetHeight + 'px');
    list.classList.add('has-bar');
    // Scroll only the contents list, never the article behind it.
    var panel = compact.matches ? nav : rail;
    var bounds = panel.getBoundingClientRect();
    var rect = link.getBoundingClientRect();
    if (rect.top < bounds.top) panel.scrollTop += rect.top - bounds.top - 12;
    else if (rect.bottom > bounds.bottom) panel.scrollTop += rect.bottom - bounds.bottom + 12;
  }
  function activate(id) {
    if (active === id) return;
    if (links[active]) { links[active].classList.remove('active'); links[active].removeAttribute('aria-current'); }
    active = id;
    if (links[id]) {
      links[id].classList.add('active');
      links[id].setAttribute('aria-current', 'location');
      currentLabel.textContent = links[id].textContent;
    }
    placeBar();
  }
  // A jump can skip the reading line entirely. Find the last heading above
  // it in the current layout, including after images load or tables reflow.
  var pending = false;
  function updateSection() {
    pending = false;
    var last = heads.length - 1;
    var root = document.scrollingElement;
    if (root.scrollTop > 0 && root.scrollTop + root.clientHeight >= root.scrollHeight - 1) {
      activate(heads[last].id);
      return;
    }
    var offset = parseFloat(getComputedStyle(heads[0]).scrollMarginTop) + 4;
    var first = 0;
    while (first < last) {
      var mid = Math.ceil((first + last) / 2);
      if (heads[mid].getBoundingClientRect().top <= offset) first = mid;
      else last = mid - 1;
    }
    activate(heads[first].id);
  }
  function scheduleUpdate() {
    if (pending) return;
    pending = true;
    requestAnimationFrame(updateSection);
  }
  window.addEventListener('scroll', scheduleUpdate, { passive: true });
  window.addEventListener('resize', function () { scheduleUpdate(); placeBar(); });
  if ('ResizeObserver' in window) new ResizeObserver(scheduleUpdate).observe(main);
  disclosure.addEventListener('toggle', placeBar);
  rail.addEventListener('click', function (event) {
    var link = event.target.closest('a[data-target]');
    if (!link) return;
    activate(link.dataset.target);
    if (compact.matches) disclosure.open = false;
  });
  rail.addEventListener('keydown', function (event) {
    if (event.key === 'Escape' && compact.matches && disclosure.open) {
      disclosure.open = false;
      summary.focus();
    }
  });
  function closeOutside(event) {
    if (compact.matches && disclosure.open && !rail.contains(event.target)) disclosure.open = false;
  }
  document.addEventListener('click', closeOutside);
  document.addEventListener('focusin', closeOutside);
  scheduleUpdate();
})();
