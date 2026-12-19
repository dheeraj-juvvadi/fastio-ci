import Foundation

/// Static, self-contained phone client. The address and port are generated
/// locally by the two listeners. The one-use ticket is never in this response.
enum PhoneRemotePage {
    static func response(host: String, port: UInt16) -> Data {
        let nonce = PhoneRemoteRandom.token()
        let endpoint = "ws://\(host):\(port)"
        let document = html.replacingOccurrences(of: "__NONCE__", with: nonce)
            .replacingOccurrences(of: "__SOCKET__", with: endpoint)
            .replacingOccurrences(of: "__PROTOCOL__", with: PhoneRemoteRequest.subprotocolName)
        let policy = "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'nonce-\(nonce)'; " +
            "connect-src \(endpoint); base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(document.utf8.count)",
            "Content-Security-Policy: \(policy)",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "X-Frame-Options: DENY",
            "X-Content-Type-Options: nosniff",
            "Cross-Origin-Resource-Policy: same-origin",
            "Permissions-Policy: camera=(), microphone=(), geolocation=()",
            "Connection: close", "", ""
        ]
        return Data((headers.joined(separator: "\r\n") + document).utf8)
    }

    static let html = #"""
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="color-scheme" content="dark">
    <meta name="referrer" content="no-referrer">
    <title>Phone remote · Fastio</title>
    <style nonce="__NONCE__">
    :root{--bg:#0c0b0a;--surface:#1d1b19;--ink:#f1ece4;--muted:#aba59b;--line:#363330;--lamp:#f04a2f;
          font:16px/1.45 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;color:var(--ink);background:var(--bg)}
    *{box-sizing:border-box}
    [hidden]{display:none!important}
    body,h1,h2,p{margin:0}
    main{max-width:480px;margin:auto;padding:calc(env(safe-area-inset-top) + 28px) max(24px,env(safe-area-inset-left)) calc(env(safe-area-inset-bottom) + 32px)}
    header,.transport,.timing,.status{display:flex;align-items:center}
    header{gap:12px}
    h1{font-size:18px;font-weight:600;letter-spacing:-.02em}
    h2{font-size:clamp(30px,8.5vw,40px);line-height:1.12;letter-spacing:-.035em;font-weight:600}
    p{color:var(--muted);max-width:33ch;margin:16px 0 0}
    svg{display:block;flex:none}
    .status{gap:8px;font-size:15px;color:var(--muted);margin:clamp(64px,21vw,112px) 0 16px}
    .status:before{content:"";height:8px;width:8px;background:var(--muted);border-radius:50%}
    .active:before{background:var(--lamp)}
    button{display:inline-flex;align-items:center;justify-content:center;cursor:pointer;min-height:48px;min-width:48px;
           border:0;border-radius:99px;font:inherit;font-weight:600;
           padding:12px 24px;color:var(--ink);background:var(--surface);touch-action:manipulation;
           -webkit-tap-highlight-color:transparent;transition:transform .12s ease-out,background-color .12s ease-out}
    button:disabled{opacity:.45;cursor:default}
    button:focus-visible{outline:3px solid var(--ink);outline-offset:5px}
    button:active:not(:disabled){transform:scale(.96)}
    button.primary{background:var(--ink);color:var(--bg)}
    #pair{margin-top:32px;gap:12px}
    #code,#elapsed{font-variant-numeric:tabular-nums;font-size:clamp(46px,15vw,72px);font-weight:500;letter-spacing:-.05em;line-height:1.1}
    #code{letter-spacing:.12em}
    #code:focus{outline:none}
    .timing{justify-content:space-between;margin:12px 0;color:var(--muted);font-size:14px;font-variant-numeric:tabular-nums}
    progress{width:100%;display:block;appearance:none;-webkit-appearance:none;background:var(--line);border:0;height:5px;
             border-radius:6px;overflow:hidden;margin-top:24px;color:var(--lamp);accent-color:var(--lamp)}
    progress::-webkit-progress-bar{background:var(--line)}
    progress::-webkit-progress-value{background:var(--lamp)}
    progress::-moz-progress-bar{background:var(--lamp)}
    .transport{gap:clamp(12px,4vw,24px);justify-content:space-between;margin:clamp(44px,15vw,80px) auto 32px}
    .transport button{width:clamp(60px,19vw,84px);aspect-ratio:1;padding:0;flex-shrink:0}
    .transport .primary{width:clamp(84px,28vw,120px)}
    .skip{width:36px;height:36px}
    .footer{border-top:1px solid var(--line);padding-top:16px;margin-top:56px}
    #disconnect{background:none;color:var(--muted);font-size:15px;padding:12px 0;font-weight:500}
    @media (hover:hover){button:hover:not(:disabled){background:#312e2b}button.primary:hover:not(:disabled){background:#fff}#disconnect:hover{color:var(--ink)}}
    @media (prefers-reduced-motion:reduce){button{transition:none}button:active:not(:disabled){transform:none}}
    @media (max-height:490px){.status{margin-top:20px}.transport{margin:24px auto}.footer{margin-top:20px}}
    </style>
    </head>
    <body>
    <main>
    <header>
    <svg width="28" height="28" viewBox="0 0 28 28" aria-hidden="true">
    <path fill="#aba59b" d="M1 10l13 7.5v7L1 17z"/><path fill="#6f6a62" d="M27 10l-13 7.5v7L27 17z"/>
    <path fill="#f1ece4" d="M1 10l13-7.5L27 10l-13 7.5z"/><path fill="#f04a2f" d="M8 10l6-3.5 6 3.5-6 3.5z"/>
    </svg>
    <h1>Phone remote</h1>
    </header>
    <div class="status" id="status" role="status">Fastio on Mac</div>
    <section id="intro">
    <h2 id="title">Pair with this Mac</h2>
    <p id="description">Check the four digits on both screens before you allow control on your Mac.</p>
    <button type="button" id="pair" class="primary" disabled>Pair
    <svg width="18" height="18" viewBox="0 0 20 20" aria-hidden="true"><path d="M3 10h14m-6-6 6 6-6 6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>
    </button>
    </section>
    <section id="verify" hidden>
    <h2 id="code" tabindex="-1"></h2>
    <p>If the digits match, choose Allow control on your Mac.</p>
    </section>
    <section id="player" hidden aria-label="Playback">
    <div id="elapsed" aria-live="off"></div>
    <div id="track">
    <progress value="0" max="1" id="progress" aria-label="Playback progress"></progress>
    <div class="timing"><span id="left"></span><span id="duration"></span></div>
    </div>
    <div class="transport">
    <button id="back" type="button" aria-label="Back 10 seconds">
    <svg class="skip" viewBox="0 0 36 36" aria-hidden="true"><path d="M22 2l-5 5 5 5M17 7a13 13 0 1 1-10 6" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linejoin="round" stroke-linecap="round"/><text x="18" y="25" text-anchor="middle" font-weight="600" font-size="13" fill="currentColor">10</text></svg>
    </button>
    <button id="toggle" type="button" class="primary" aria-label="Pause">
    <svg width="40" height="40" viewBox="0 0 40 40" aria-hidden="true">
    <path id="pauseIcon" d="M13 9v22m14-22v22" stroke="currentColor" stroke-width="7" stroke-linecap="round"/>
    <path id="playIcon" d="M12 7q0-3 3-1l20 12q3 2 0 4L15 34q-3 2-3-1z" fill="currentColor" hidden/>
    </svg>
    </button>
    <button id="forward" type="button" aria-label="Forward 10 seconds">
    <svg class="skip" viewBox="0 0 36 36" aria-hidden="true"><path d="M22 2l-5 5 5 5M17 7a13 13 0 1 1-10 6" transform="translate(36 0) scale(-1 1)" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linejoin="round" stroke-linecap="round"/><text x="18" y="25" text-anchor="middle" font-weight="600" font-size="13" fill="currentColor">10</text></svg>
    </button>
    </div>
    </section>
    <div class="footer" id="footer" hidden><button type="button" id="disconnect">Disconnect</button></div>
    <noscript>Enable JavaScript on your phone to use this remote.</noscript>
    </main>
    <script nonce="__NONCE__">
    (() => {
      'use strict';
      const byId = id => document.getElementById(id);
      let ticket = location.hash.slice(1);
      let socket = null, paused = false, timeout;
      function show(id) {
        for (const section of ['intro','verify','player']) byId(section).hidden = section !== id;
        byId('footer').hidden = id === 'intro';
      }
      function status(value, active = false) {
        const label = byId('status');
        if (label.textContent !== value) label.textContent = value;
        label.classList.toggle('active', active);
      }
      function end() {
        const old = socket;
        socket = null;
        if (old) old.close();
        clearTimeout(timeout);
        ticket = '';
        show('intro');
        byId('code').textContent = '';
        byId('title').textContent = 'Scan a new code';
        byId('description').textContent = 'In Fastio, open Phone remote and choose Show QR Code.';
        byId('pair').hidden = true;
        status('Disconnected');
      }
      try { history.replaceState(null, '', location.pathname); } catch { end(); return; }
      if (!/^[A-Za-z0-9_-]{43}$/.test(ticket)) { end(); return; }
      function time(value) {
        const h = Math.floor(value / 3600), m = Math.floor(value / 60) % 60, s = value % 60;
        const pad = x => String(x).padStart(2, '0');
        return (h ? h + ':' : '') + pad(m) + ':' + pad(s);
      }
      function update(data) {
        if (data.kind === 'verify') {
          clearTimeout(timeout);
          show('verify');
          byId('code').textContent = data.code;
          byId('code').setAttribute('aria-label', 'Pairing digits ' + data.code.split('').join(' '));
          status('Waiting for your Mac');
          byId('code').focus();
          return;
        }
        if (data.kind === 'busy') { status('Waiting for playback'); return; }
        if (data.kind !== 'state') { end(); return; }
        const initial = byId('player').hidden;
        show('player');
        paused = data.paused;
        status(!data.ready || data.buffering ? 'Buffering' : paused ? 'Paused' : 'Playing', true);
        byId('code').textContent = '';
        byId('elapsed').textContent = data.elapsed == null ? '—' : time(data.elapsed);
        const seekable = data.duration > 0 && data.elapsed != null;
        byId('track').hidden = !seekable;
        if (seekable) {
          byId('progress').max = data.duration;
          byId('progress').value = data.elapsed;
          byId('left').textContent = time(Math.max(0, data.duration - data.elapsed)) + ' left';
          byId('duration').textContent = time(data.duration);
        }
        byId('pauseIcon').toggleAttribute('hidden', paused);
        byId('playIcon').toggleAttribute('hidden', !paused);
        byId('toggle').setAttribute('aria-label', paused ? 'Play' : 'Pause');
        byId('toggle').disabled = !data.ready;
        byId('back').disabled = byId('forward').disabled = !data.ready || !seekable;
        if (initial) byId('toggle').focus({preventScroll:true});
      }
      function send(command) {
        if (socket && socket.readyState === WebSocket.OPEN) socket.send(command);
      }
      byId('pair').disabled = false;
      byId('pair').onclick = () => {
        byId('pair').disabled = true;
        status('Connecting');
        timeout = setTimeout(end, 10000);
        try { socket = new WebSocket('__SOCKET__/', '__PROTOCOL__'); }
        catch { end(); return; }
        socket.onopen = () => { send(ticket); ticket = ''; };
        socket.onmessage = event => {
          if (!socket) return;
          try { update(JSON.parse(event.data)); } catch { end(); }
        };
        socket.onerror = socket.onclose = end;
      };
      byId('back').onclick = () => send('back');
      byId('forward').onclick = () => send('forward');
      byId('toggle').onclick = () => send(paused ? 'play' : 'pause');
      byId('disconnect').onclick = () => { send('disconnect'); end(); };
      window.addEventListener('pagehide', end);
      window.addEventListener('keydown', event => {
        if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || event.repeat) return;
        if (event.key === 'Escape' && socket) byId('disconnect').click();
        if (byId('player').hidden) return;
        if (event.key === 'ArrowLeft') byId('back').click();
        if (event.key === 'ArrowRight') byId('forward').click();
      });
    })();
    </script>
    </body>
    </html>
    """#
}
