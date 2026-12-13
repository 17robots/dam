/* Shared browser console helpers (`kit/ui`) for dial, door, and desk portals.
 * Served at `/ui/console.js` alongside `/ui/style.css`. Zero dependencies.
 * `deck` stays 100% zero-JS and does not load this file. */
(function (global) {
  "use strict";

  const THEMES = { dark: true, light: true, warm: true };
  const SUITE_ORDER = ["dial", "door", "desk", "deck"];

  function esc(s) {
    return String(s ?? "").replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function fmtTime(ts) {
    if (!ts) return "—";
    try { return new Date(ts * 1000).toLocaleTimeString(); } catch (_) { return String(ts); }
  }

  function fmtDateTime(ts) {
    if (!ts) return "—";
    try { return new Date(ts * 1000).toLocaleString(); } catch (_) { return String(ts); }
  }

  function fmtAge(ts) {
    if (!ts) return "—";
    const diff = Math.max(0, Math.floor(Date.now() / 1000) - ts);
    if (diff < 60) return diff + "s ago";
    if (diff < 3600) return Math.floor(diff / 60) + "m ago";
    if (diff < 86400) return Math.floor(diff / 3600) + "h ago";
    return Math.floor(diff / 86400) + "d ago";
  }

  function fmtBytes(n) {
    const v = Number(n || 0);
    if (v >= 1073741824) return (v / 1073741824).toFixed(v % 1073741824 === 0 ? 0 : 1) + " GiB";
    if (v >= 1048576) return (v / 1048576).toFixed(1).replace(/\.0$/, "") + " MiB";
    if (v >= 1024) return (v / 1024).toFixed(1).replace(/\.0$/, "") + " KiB";
    return v + " B";
  }

  function fmtDuration(secs) {
    const s = Number(secs || 0);
    if (s >= 3600 && s % 3600 === 0) return (s / 3600) + "h";
    if (s >= 60 && s % 60 === 0) return (s / 60) + "m";
    return s + "s";
  }

  function toast(msg, ms) {
    const el = document.getElementById("toast");
    if (!el) return;
    el.textContent = String(msg ?? "");
    el.classList.remove("hidden");
    clearTimeout(el._kitToastTimer);
    el._kitToastTimer = setTimeout(function () {
      el.classList.add("hidden");
    }, ms || 4000);
  }

  async function copyText(text, label) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(String(text ?? ""));
      } else {
        const ta = document.createElement("textarea");
        ta.value = String(text ?? "");
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        document.execCommand("copy");
        document.body.removeChild(ta);
      }
      toast(label ? "Copied " + label : "Copied to clipboard");
      return true;
    } catch (_) {
      toast("Copy failed — select and copy manually");
      return false;
    }
  }

  function activeTheme() {
    const attr = document.documentElement.getAttribute("data-theme");
    if (THEMES[attr]) return attr;
    return (window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches) ? "dark" : "light";
  }

  function syncThemeButtons() {
    const cur = activeTheme();
    document.querySelectorAll("[data-theme-pick], [data-theme-set]").forEach(function (btn) {
      const val = btn.getAttribute("data-theme-pick") || btn.getAttribute("data-theme-set");
      btn.classList.toggle("active", val === cur);
    });
  }

  function setTheme(theme, storageKey) {
    if (!THEMES[theme]) return;
    document.documentElement.setAttribute("data-theme", theme);
    try {
      if (storageKey) localStorage.setItem(storageKey, theme);
      localStorage.setItem("kit_theme", theme);
    } catch (_) {}
    syncThemeButtons();
  }

  function initTheme(storageKey) {
    try {
      const saved = (storageKey && localStorage.getItem(storageKey)) || localStorage.getItem("kit_theme");
      if (THEMES[saved]) document.documentElement.setAttribute("data-theme", saved);
    } catch (_) {}
    syncThemeButtons();
    document.querySelectorAll("[data-theme-pick], [data-theme-set]").forEach(function (btn) {
      if (btn._kitThemeBound) return;
      btn._kitThemeBound = true;
      btn.addEventListener("click", function () {
        const val = btn.getAttribute("data-theme-pick") || btn.getAttribute("data-theme-set");
        setTheme(val, storageKey);
      });
    });
  }

  function renderSuiteLinks(elOrId, currentApp, links) {
    const el = typeof elOrId === "string" ? document.getElementById(elOrId) : elOrId;
    if (!el) return;
    const map = links || {};
    const items = [];
    for (let i = 0; i < SUITE_ORDER.length; i++) {
      const app = SUITE_ORDER[i];
      const url = typeof map[app] === "string" ? map[app].trim() : "";
      const safe = url && (url.startsWith("http://") || url.startsWith("https://"));
      if (app === currentApp) {
        items.push('<span class="suite-chip current"><span class="suite-dot ' + app + '"></span>' + app + "</span>");
      } else if (safe) {
        items.push('<a class="suite-chip" href="' + esc(url) + '" rel="noopener noreferrer"><span class="suite-dot ' + app + '"></span>' + app + "</a>");
      }
    }
    const hasSibling = items.some(function (h) { return h.indexOf("<a ") === 0; });
    if (!hasSibling) {
      el.classList.add("hidden");
      el.innerHTML = "";
      return;
    }
    el.innerHTML = '<div class="nav-label">17robots suite</div><div class="suite-grid">' + items.join("") + "</div>";
    el.classList.remove("hidden");
  }

  global.KitUI = {
    esc: esc,
    fmtTime: fmtTime,
    fmtDateTime: fmtDateTime,
    fmtAge: fmtAge,
    fmtBytes: fmtBytes,
    fmtDuration: fmtDuration,
    toast: toast,
    copyText: copyText,
    activeTheme: activeTheme,
    syncThemeButtons: syncThemeButtons,
    setTheme: setTheme,
    initTheme: initTheme,
    renderSuiteLinks: renderSuiteLinks,
  };
})(window);
