// The wrapper relays theme, focus and size changes for one sandboxed page.
'use strict';
(() => {
  const params = new URLSearchParams(location.hash.slice(1));
  history.replaceState(null, '', location.pathname);
  const root = document.documentElement;
  const page = document.getElementById('page');
  const dark = matchMedia('(prefers-color-scheme: dark)');
  const key = params.get('inline');
  let scheme = params.get('theme') || 'system';
  let height = 0;
  let sent = 0;

  // The embedding client sees changes of the address fragment, and the key
  // tells it that they come from here.
  const tell = (event) => {
    if (key) location.replace(`#goblins:${key}:${++sent}:${event}`);
  };
  const theme = () =>
    scheme === 'light' || scheme === 'dark' ? scheme : dark.matches ? 'dark' : 'light';
  const post = (message) => page.contentWindow.postMessage(message, '*');
  const showTheme = () => {
    root.style.colorScheme = scheme === 'system' ? '' : scheme;
    post({ goblins: 'theme', theme: theme() });
  };
  // Font scaling can make a CSS pixel differ from the client's, so the width
  // goes along for comparison.
  const showHeight = () => {
    const border = page.offsetHeight - page.clientHeight;
    if (height) tell(`height:${Math.ceil(height + border)}:${innerWidth}`);
  };
  const resized = (value) => {
    if (Number.isFinite(value) && value > 0 && value !== height) {
      height = value;
      showHeight();
    }
  };
  addEventListener('message', ({ source, data }) => {
    if (source !== page.contentWindow || !data || typeof data !== 'object') return;
    if (data.goblins === 'height') resized(data.height);
  });

  const focus = (on, color) => {
    document.body.classList.toggle('focused', on);
    document.body.style.setProperty('--accent', color);
    if (on) page.contentWindow.focus();
    else page.blur();
  };
  window.goblins = {
    focus,
    theme: (value) => {
      scheme = value;
      showTheme();
    },
  };
  if (key) {
    document.body.classList.add('inline');
    addEventListener('pointerdown', () => tell('focus'));
    // While the page has no focus, the wheel belongs to the conversation.
    addEventListener('wheel', ({ deltaY }) => tell(`wheel:${Math.round(deltaY)}`));
  }
  dark.addEventListener('change', showTheme);
  let width = innerWidth;
  addEventListener('resize', () => {
    if (innerWidth === width) return;
    width = innerWidth;
    showHeight();
  });
  page.addEventListener('load', () => {
    showTheme();
    tell('loaded');
  });

  page.title = document.title;
  page.src = 'document';
})();
