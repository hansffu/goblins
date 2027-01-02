// The trusted page around one embed. It is the only code on this origin, and
// the only holder of the credential that lets an MCP App reach its server.
'use strict';
(() => {
  const params = new URLSearchParams(location.hash.slice(1));
  // Keep the ticket out of the address bar and the browser history.
  history.replaceState(null, '', location.pathname);
  const root = document.documentElement;
  const page = document.getElementById('page');
  const notice = document.getElementById('notice');
  const dark = matchMedia('(prefers-color-scheme: dark)');
  const key = params.get('inline');
  let scheme = params.get('theme') || 'system';
  let app = null;
  let credential = null;
  let height = 0;
  let sent = 0;
  let ready = false;

  // The embedding client sees changes of the address fragment, and the key
  // tells it that they come from here.
  const tell = (event) => {
    if (key) location.replace(`#goblins:${key}:${++sent}:${event}`);
  };
  const theme = () =>
    scheme === 'light' || scheme === 'dark' ? scheme : dark.matches ? 'dark' : 'light';
  const post = (message) => page.contentWindow.postMessage(message, '*');
  const context = () => ({
    theme: theme(),
    displayMode: 'inline',
    availableDisplayModes: ['inline'],
    containerDimensions: { width: innerWidth },
  });
  const showTheme = () => {
    root.style.colorScheme = scheme === 'system' ? '' : scheme;
    if (!app) post({ goblins: 'theme', theme: theme() });
    else if (ready) notify('ui/notifications/host-context-changed', context());
  };
  // Font scaling can make a CSS pixel differ from the client's, so the width
  // goes along for comparison.
  const showHeight = () => {
    const border = page.offsetHeight - page.clientHeight;
    if (height) tell(`height:${Math.ceil(height + notice.offsetHeight + border)}:${innerWidth}`);
  };
  const readOnly = () => {
    credential = null;
    notice.textContent = 'Read-only: this app is not connected to its server.';
    notice.hidden = false;
    showHeight();
  };

  const send = async (path, body) => {
    const response = await fetch(path, { method: 'POST', body: JSON.stringify(body) });
    return { status: response.status, body: await response.json() };
  };
  const rpc = async (method, parameters) => {
    if (!credential) return { error: { code: -32000, message: 'This view is read-only.' } };
    const { status, body } = await send('rpc', { credential, method, params: parameters });
    if (status === 403) readOnly();
    return status === 200 ? body : { error: { code: -32000, message: body.error } };
  };
  const notify = (method, parameters) => post({ jsonrpc: '2.0', method, params: parameters });

  const answer = async (method, parameters) => {
    switch (method) {
      case 'ui/initialize':
        return {
          result: {
            protocolVersion: '2026-01-26',
            hostInfo: { name: 'Goblins', version: '1' },
            hostCapabilities: credential
              ? { serverTools: {}, serverResources: {}, message: { text: {} } }
              : {},
            hostContext: context(),
          },
        };
      case 'ping':
        return { result: {} };
      case 'tools/call':
      case 'resources/read':
      case 'ui/message':
        return rpc(method, parameters);
      default:
        return { error: { code: -32601, message: 'Method not found' } };
    }
  };
  const fromApp = async ({ id, method, params: parameters }) => {
    if (typeof method !== 'string') return;
    if (id !== undefined) {
      const reply = await answer(method, parameters).catch((error) => ({
        error: { code: -32000, message: String(error) },
      }));
      post({ jsonrpc: '2.0', id, ...reply });
    } else if (method === 'ui/notifications/initialized') {
      ready = true;
      notify('ui/notifications/tool-input', { arguments: app.input || {} });
      notify('ui/notifications/tool-result', app.result);
    } else if (method === 'ui/notifications/size-changed') {
      resized(parameters?.height);
    }
  };
  const resized = (value) => {
    if (Number.isFinite(value) && value > 0 && value !== height) {
      height = value;
      showHeight();
    }
  };
  addEventListener('message', ({ source, data }) => {
    if (source !== page.contentWindow || !data || typeof data !== 'object') return;
    if (app) fromApp(data);
    else if (data.goblins === 'height') resized(data.height);
  });

  const close = () => {
    if (ready) post({ jsonrpc: '2.0', id: 'teardown', method: 'ui/resource-teardown', params: { reason: 'closed' } });
  };
  const focus = (on, color) => {
    document.body.classList.toggle('focused', on);
    document.body.style.setProperty('--accent', color);
    if (on) page.contentWindow.focus();
    else page.blur();
  };
  window.goblins = {
    focus,
    close,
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
    if (ready) showTheme();
    if (innerWidth === width) return;
    width = innerWidth;
    showHeight();
  });
  addEventListener('pagehide', close);
  page.addEventListener('load', () => {
    showTheme();
    tell('loaded');
  });

  (async () => {
    const response = await fetch('data');
    if (!response.ok) throw new Error(response.statusText);
    const data = await response.json();
    document.title = page.title = data.title;
    app = data.app;
    if (app) {
      const ticket = params.get('ticket');
      const granted = ticket && (await send('connect', { ticket }));
      if (granted && granted.status === 200) {
        credential = granted.body.credential;
        setInterval(() => credential && rpc('status').catch(() => {}), 5000);
      } else readOnly();
    }
    page.src = 'document';
  })().catch(() => {
    notice.textContent = 'This page could not be loaded.';
    notice.hidden = false;
    tell('failed');
  });
})();
