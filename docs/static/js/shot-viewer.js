(function () {
  var viewer = document.querySelector('.shot-viewer');
  if (!viewer || !viewer.showModal) return;
  var stage = viewer.querySelector('.shot-stage');
  var image = stage.querySelector('img');
  var output = viewer.querySelector('output');
  var smaller = viewer.querySelector('[data-zoom="-1"]');
  var larger = viewer.querySelector('[data-zoom="1"]');
  var opener;
  var steps = [100, 125, 150, 200, 300, 400];
  var level;
  function setLevel(next) {
    if (level === next) return;
    level = next;
    output.value = steps[level] + '%';
    image.style.width = output.value;
    smaller.disabled = level === 0;
    larger.disabled = level === steps.length - 1;
  }

  // Keep the same area in view when zooming. The scrollable stage also
  // supports arrow keys and touch panning without custom gesture handlers.
  function zoom(delta) {
    var next = level + delta;
    if (next < 0 || next >= steps.length) return;
    var x = (stage.scrollLeft + stage.clientWidth / 2) / stage.scrollWidth;
    var y = (stage.scrollTop + stage.clientHeight / 2) / stage.scrollHeight;
    setLevel(next);
    stage.scrollLeft = x * stage.scrollWidth - stage.clientWidth / 2;
    stage.scrollTop = y * stage.scrollHeight - stage.clientHeight / 2;
  }

  // Some captures have extra rows. Fit the entire image at the first step.
  image.addEventListener('load', function () {
    viewer.style.setProperty('--shot-ratio', image.naturalWidth / image.naturalHeight);
  });

  var article = document.querySelector('.document-body');
  article.querySelectorAll('.tui-shot img, .tui-gallery img').forEach(function (shot) {
    var button = document.createElement('button');
    button.type = 'button';
    button.className = 'shot-open';
    button.setAttribute('aria-haspopup', 'dialog');
    button.setAttribute('aria-label', viewer.dataset.open + ' — ' + shot.alt);
    shot.before(button);
    button.appendChild(shot);
  });
  article.addEventListener('click', function (event) {
    var button = event.target.closest('.shot-open');
    if (!button) return;
    var shot = button.firstElementChild;
    opener = button;
    image.alt = shot.alt;
    image.src = shot.currentSrc || shot.src;
    setLevel(0);
    viewer.showModal();
    stage.scrollTo(0, 0);
  });

  smaller.addEventListener('click', function () { zoom(-1); });
  larger.addEventListener('click', function () { zoom(1); });
  viewer.querySelector('[autofocus]').addEventListener('click', function () { viewer.close(); });
  viewer.addEventListener('click', function (event) {
    if (event.target === viewer) viewer.close();
  });
  viewer.addEventListener('keydown', function (event) {
    if (event.ctrlKey || event.metaKey || event.altKey) return;
    if (event.key === '+' || event.key === '=') zoom(1);
    if (event.key === '-') zoom(-1);
  });
  viewer.addEventListener('close', function () {
    image.removeAttribute('src');
    opener.focus({ preventScroll: true });
  });
})();
