(function () {
  var rail = document.getElementById('tocRail');
  var main = document.getElementById('main');
  if (!rail || !main) return;
  var heads = main.querySelectorAll('h2[id], h3[id]');
  var placeholder = main.querySelector('.toc-placeholder');
  function addAnchor(heading, href, label) {
    var anchor = document.createElement('a');
    anchor.className = 'h-anchor';
    anchor.href = href;
    anchor.setAttribute('aria-label', label);
    anchor.textContent = '#';
    heading.appendChild(anchor);
  }
  if (heads.length < 2) {
    if (heads.length) addAnchor(heads[0], '#' + heads[0].id, heads[0].textContent);
    rail.remove();
    if (placeholder) placeholder.remove();
    return;
  }

  var title = rail.dataset.title || 'On this page';
  var links = Object.create(null);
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
  var groupCount = 0;

  heads.forEach(function (heading) {
    var label = heading.textContent;
    var href = '#' + heading.id;
    var item = document.createElement('li');
    var link = document.createElement('a');
    link.href = href;
    link.textContent = label;
    link.dataset.target = heading.id;
    links[heading.id] = link;
    item.appendChild(link);
    if (heading.tagName === 'H3' && list.lastElementChild) {
      if (!sub) {
        sub = document.createElement('ul');
        list.lastElementChild.appendChild(sub);
        if (heads.length >= 12) addToggle(sub);
      }
      sub.appendChild(item);
    } else {
      list.appendChild(item);
      sub = null;
    }
    addAnchor(heading, href, label);
  });
  // Keep short outlines flat. On long pages, leave the heading link and
  // the disclosure as separate keyboard targets.
  function setExpanded(group, open) {
    var children = group.lastElementChild;
    if (children.hidden === !open) return;
    children.hidden = !open;
    children.previousElementSibling.setAttribute('aria-expanded', String(open));
  }
  function addToggle(children) {
    var group = children.parentElement;
    group.className = 'toc-group';
    children.id = 'toc-children-' + groupCount++;
    var toggle = document.createElement('button');
    toggle.type = 'button';
    toggle.setAttribute('aria-label', group.firstElementChild.textContent);
    toggle.setAttribute('aria-controls', children.id);
    group.insertBefore(toggle, children);
    setExpanded(group, false);
  }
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
  }
  placeContents();
  compact.addEventListener('change', placeContents);

  var active = null;
  // The gold marker on the rail is the list's own ::before, placed from here
  // through two custom properties so it glides between entries instead of
  // jumping; the stylesheet owns the look and the transition.
  var barTop, barHeight;
  function placeBar(reveal) {
    if (!disclosure.open) return;
    var link = links[active];
    // A manually collapsed group still marks the parent heading.
    if (link && link.closest('ul[hidden]')) link = link.closest('.toc-group').firstElementChild;
    if (!link) return;
    var height = link.offsetHeight;
    if (!height) return;
    var top = link.offsetTop;
    // Read all positions before writing a style or scrolling the rail.
    if (reveal !== false) {
      var panel = compact.matches ? nav : rail;
      var bounds = panel.getBoundingClientRect();
      var rect = link.getBoundingClientRect();
      if (rect.top < bounds.top) panel.scrollTop += rect.top - bounds.top - 12;
      else if (rect.bottom > bounds.bottom) panel.scrollTop += rect.bottom - bounds.bottom + 12;
    }
    if (barTop === undefined) list.classList.add('has-bar');
    if (barTop !== top) list.style.setProperty('--toc-y', top + 'px');
    if (barHeight !== height) list.style.setProperty('--toc-h', height + 'px');
    barTop = top;
    barHeight = height;
  }
  var resized = false;
  function activate(id) {
    if (active === id) {
      if (resized) placeBar();
      resized = false;
      return;
    }
    resized = false;
    var previous = links[active] && links[active].closest('.toc-group');
    var group = links[id] && links[id].closest('.toc-group');
    if (previous && previous !== group && !previous.contains(document.activeElement)) {
      setExpanded(previous, false);
    }
    if (group) setExpanded(group, true);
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
  var offset;
  var section = 0;
  function updateSection() {
    pending = false;
    var last = heads.length - 1;
    var root = document.scrollingElement;
    if (root.scrollTop > 0 && root.scrollTop + root.clientHeight >= root.scrollHeight - 1) {
      section = last;
      activate(heads[last].id);
      return;
    }
    if (offset === undefined) offset = parseFloat(getComputedStyle(heads[0]).scrollMarginTop) + 4;
    // A normal scroll stays between the same two headings. Check both
    // boundaries in the current layout before searching after a jump.
    var first = section;
    if (first > 0 && heads[first].getBoundingClientRect().top > offset) {
      last = first - 1;
      first = 0;
    } else if (first < last && heads[first + 1].getBoundingClientRect().top <= offset) {
      first++;
    } else {
      last = first;
    }
    while (first < last) {
      var mid = Math.ceil((first + last) / 2);
      if (heads[mid].getBoundingClientRect().top <= offset) first = mid;
      else last = mid - 1;
    }
    section = first;
    activate(heads[first].id);
  }
  function scheduleUpdate() {
    if (pending) return;
    pending = true;
    requestAnimationFrame(updateSection);
  }
  window.addEventListener('scroll', scheduleUpdate, { passive: true });
  function resize() {
    offset = undefined;
    resized = true;
    scheduleUpdate();
  }
  window.addEventListener('resize', resize);
  if ('ResizeObserver' in window) new ResizeObserver(resize).observe(main);
  disclosure.addEventListener('toggle', placeBar);
  rail.addEventListener('click', function (event) {
    var toggle = event.target.closest('button');
    if (toggle) {
      setExpanded(toggle.parentElement, toggle.nextElementSibling.hidden);
      placeBar(false);
      return;
    }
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
