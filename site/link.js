// Opens Skibo with a link a friend sent: an invite (/add/#code) or a
// connection link (/connect/#code). The code after "#" never leaves this
// phone: browsers don't send it to the website, and this page sends nothing.
(function () {
  'use strict';
  var kind = document.body.getAttribute('data-kind');
  var code = location.hash.slice(1);
  var ok = /^[A-Za-z0-9_.-]{20,16000}$/.test(code);
  var android = /Android/i.test(navigator.userAgent);
  var missing = /[?&]get\b/.test(location.search);
  var $ = function (id) { return document.getElementById(id); };
  var show = function (id, on) { $(id).hidden = !on; };

  show('bad', !ok);
  show('good', ok);
  if (!ok) return;

  // skibo://add/<code> by way of Chrome's intent: link. Without Skibo, Chrome
  // comes back here with ?get, and the page leads with the download.
  var back = location.origin + location.pathname + '?get#' + code;
  var open = 'intent://' + kind + '/' + code + '#Intent;scheme=skibo;package=app.skibo.messenger;' +
    'S.browser_fallback_url=' + encodeURIComponent(back) + ';end';
  $('open').href = android ? open : 'skibo://' + kind + '/' + code;
  show('android-only', !android);
  show('missing', android && missing);

  $('copy').addEventListener('click', function () {
    var link = location.origin + location.pathname + '#' + code;
    var done = function () { $('copy').textContent = 'Link copied'; };
    if (navigator.clipboard) navigator.clipboard.writeText(link).then(done, function () {});
  });

  // Who sent the invite: their name is in it (compressed JSON).
  if (kind !== 'add' || typeof DecompressionStream === 'undefined') return;
  try {
    var b64 = code.replace(/-/g, '+').replace(/_/g, '/');
    var bin = atob(b64 + '==='.slice((b64.length + 3) % 4));
    var bytes = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    var stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
    new Response(stream).json().then(function (card) {
      if (card && typeof card.n === 'string' && card.n.trim()) {
        $('who').textContent = card.n.trim().slice(0, 60) + ' invited you to Skibo';
      }
    }, function () {});
  } catch (e) { /* the generic heading stays */ }
})();
