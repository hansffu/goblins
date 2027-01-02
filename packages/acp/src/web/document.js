// Added to the end of each visualization. It reports the content height and
// applies the viewer's light or dark theme. It grants the page nothing.
(() => {
  const root = document.documentElement;
  let last = 0;
  let viewport = 0;
  let step = 0;
  let repeats = 0;
  const report = () => {
    let height = root.getBoundingClientRect().height;
    if (document.compatMode === 'CSS1Compat') height = Math.max(height, document.body.scrollHeight);
    height = Math.ceil(height);
    if (height === last) return;
    // A page sized by its viewport can outgrow every height it is given.
    const grown = height - last;
    repeats = grown > 0 && grown === step && innerHeight !== viewport ? repeats + 1 : 0;
    if (repeats > 3) return;
    step = grown;
    last = height;
    viewport = innerHeight;
    parent.postMessage({ goblins: 'height', height }, '*');
  };
  addEventListener('message', ({ source, data }) => {
    if (source !== parent || !data || data.goblins !== 'theme') return;
    root.dataset.theme = data.theme;
    root.style.colorScheme = data.theme;
  });
  const observer = new ResizeObserver(report);
  observer.observe(root);
  observer.observe(document.body);
  report();
})();
