// Binding refresh banner (HST-37): shows the pending refresh codes that a
// Controller app is waiting on, so someone at the host can read them out.
(function () {
  var banner = document.getElementById("refresh-banner");
  if (!banner) return;

  function mmss(seconds) {
    var s = Math.max(0, Math.floor(seconds));
    var rest = s % 60;
    return Math.floor(s / 60) + ":" + (rest < 10 ? "0" : "") + rest;
  }

  function render(pending) {
    banner.textContent = "";
    pending.forEach(function (p) {
      var row = document.createElement("div");
      row.textContent =
        "Binding refresh code " + p.code + ": " + p.client_id +
        " asks for " + p.device_name + " (expires in " + mmss(p.expires_in_s) + ")";
      banner.appendChild(row);
    });
    banner.hidden = pending.length === 0;
  }

  function poll() {
    fetch("/api/bind/refresh")
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (body) { if (body && Array.isArray(body.pending)) render(body.pending); })
      .catch(function () { /* leave the banner as it is */ });
  }

  poll();
  setInterval(poll, 3000);
})();
