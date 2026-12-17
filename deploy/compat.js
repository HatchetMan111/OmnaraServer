/* Omnara LAN-HTTP compatibility shim (injected by the Proxmox installer).
 * Browsers expose crypto.randomUUID() and navigator.clipboard only in secure
 * contexts (HTTPS or localhost). On a plain-HTTP LAN origin the console would
 * crash after login with "crypto.randomUUID is not a function". The bytes for
 * UUIDs still come from crypto.getRandomValues(), which is available in
 * insecure contexts and remains CSPRNG-backed. For internet exposure use
 * HTTPS via --public-url instead.
 */
(function () {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID !== 'function') {
    var uuid = function () {
      var bytes = new Uint8Array(16);
      crypto.getRandomValues(bytes);
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      var hex = [];
      for (var i = 0; i < 16; i++) {
        hex.push((bytes[i] + 0x100).toString(16).slice(1));
      }
      return (
        hex.slice(0, 4).join('') + '-' +
        hex.slice(4, 6).join('') + '-' +
        hex.slice(6, 8).join('') + '-' +
        hex.slice(8, 10).join('') + '-' +
        hex.slice(10, 16).join('')
      );
    };
    try {
      Object.defineProperty(crypto, 'randomUUID', { value: uuid, configurable: true });
    } catch (e) {
      try { crypto.randomUUID = uuid; } catch (e2) { /* ignore */ }
    }
  }
  if (typeof navigator !== 'undefined' && navigator.clipboard === undefined) {
    try {
      navigator.clipboard = {
        writeText: function (text) {
          return new Promise(function (resolve) {
            try {
              var ta = document.createElement('textarea');
              ta.value = String(text);
              ta.setAttribute('readonly', '');
              ta.style.position = 'fixed';
              ta.style.top = '-1000px';
              ta.style.opacity = '0';
              document.body.appendChild(ta);
              ta.select();
              document.execCommand('copy');
              document.body.removeChild(ta);
            } catch (e) { /* ignore */ }
            resolve();
          });
        }
      };
    } catch (e) { /* ignore */ }
  }
})();
