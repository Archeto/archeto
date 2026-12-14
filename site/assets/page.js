(function () {
  "use strict";
  var ua = navigator.userAgent || "";
  var platform = null;
  if (/Mac/.test(ua) && !/iPhone|iPad/.test(ua)) platform = "mac_arm";
  else if (/Linux/.test(ua) && !/Android/.test(ua)) platform = "linux_appimage";

  function highlight(key) {
    var card = document.querySelector('.card[data-platform="' + key + '"]:not(.missing)');
    if (!card) return;
    card.classList.add("recommended");
    var note = document.getElementById("detected");
    note.textContent = "Recommended for your system: " + card.querySelector("h3").textContent;
    note.hidden = false;
  }

  if (platform === "mac_arm" && navigator.userAgentData && navigator.userAgentData.getHighEntropyValues) {
    navigator.userAgentData.getHighEntropyValues(["architecture"]).then(function (v) {
      highlight(v.architecture === "x86" ? "mac_intel" : "mac_arm");
    }, function () { highlight(platform); });
  } else if (platform) {
    highlight(platform);
  }

  document.querySelectorAll("button[data-copy]").forEach(function (b) {
    b.addEventListener("click", function () {
      var text = document.getElementById(b.dataset.copy).textContent;
      if (navigator.clipboard) navigator.clipboard.writeText(text);
      b.textContent = "Copied";
      setTimeout(function () { b.textContent = "Copy"; }, 1500);
    });
  });
})();
