/* Shared browser console helpers (`kit/ui`) for dial, door, and desk portals.
 * Served at `/ui/console.js` alongside `/ui/style.css`. Zero dependencies.
 * `deck` stays 100% zero-JS and does not load this file. */
(function (global) {
  "use strict";

  const THEMES = { dark: true, light: true, warm: true };
  const SUITE_ORDER = ["dial", "door", "desk", "deck"];
  const ESC_MAP = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" };
  const ESC_RE = /[&<>"']/g;
  let timeFmt = null;
  let dateTimeFmt = null;

  function escChar(c) {
    return ESC_MAP[c];
  }

  function esc(s) {
    return String(s ?? "").replace(ESC_RE, escChar);
  }

  function getTimeFmt() {
    if (!timeFmt && typeof Intl !== "undefined" && Intl.DateTimeFormat) {
      timeFmt = new Intl.DateTimeFormat(undefined, {
        hour: "numeric",
        minute: "numeric",
        second: "numeric",
      });
    }
    return timeFmt;
  }

  function getDateTimeFmt() {
    if (!dateTimeFmt && typeof Intl !== "undefined" && Intl.DateTimeFormat) {
      dateTimeFmt = new Intl.DateTimeFormat(undefined, {
        year: "numeric",
        month: "numeric",
        day: "numeric",
        hour: "numeric",
        minute: "numeric",
        second: "numeric",
      });
    }
    return dateTimeFmt;
  }

  function fmtTime(ts) {
    if (!ts) return "—";
    try {
      const fmt = getTimeFmt();
      return fmt ? fmt.format(ts * 1000) : new Date(ts * 1000).toLocaleTimeString();
    } catch (_) { return String(ts); }
  }

  function fmtDateTime(ts) {
    if (!ts) return "—";
    try {
      const fmt = getDateTimeFmt();
      return fmt ? fmt.format(ts * 1000) : new Date(ts * 1000).toLocaleString();
    } catch (_) { return String(ts); }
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

  function initMobileSidebar() {
    document.querySelectorAll(".sidebar").forEach(function (sb) {
      if (sb._kitMobileNavBound) return;
      sb._kitMobileNavBound = true;
      const checkbox = sb.querySelector(":scope > .sidebar-toggle");
      if (checkbox) {
        sb.addEventListener("click", function (ev) {
          if (checkbox.checked && ev.target.closest(".nav-item")) checkbox.checked = false;
        });
        document.addEventListener("keydown", function (ev) {
          if (ev.key === "Escape" && checkbox.checked) checkbox.checked = false;
        });
        return;
      }
      if (sb.querySelector("details.sidebar-drawer")) return;
      const brandRow = sb.querySelector(".brand-row");
      if (!brandRow) return;
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "sidebar-menu-btn";
      btn.setAttribute("aria-expanded", "false");
      btn.setAttribute("aria-label", "Toggle navigation menu");
      btn.innerHTML = '<span class="sidebar-menu-icon" aria-hidden="true"></span><span>Menu</span>';
      brandRow.appendChild(btn);
      sb.dataset.mobileNav = "ready";
      function setOpen(open) {
        sb.classList.toggle("mobile-open", open);
        btn.setAttribute("aria-expanded", String(open));
      }
      btn.addEventListener("click", function () {
        setOpen(!sb.classList.contains("mobile-open"));
      });
      sb.addEventListener("click", function (ev) {
        if (sb.classList.contains("mobile-open") && ev.target.closest(".nav-item")) setOpen(false);
      });
      document.addEventListener("keydown", function (ev) {
        if (ev.key === "Escape" && sb.classList.contains("mobile-open")) setOpen(false);
      });
    });
  }

  function initTheme(storageKey) {
    try {
      const saved = (storageKey && localStorage.getItem(storageKey)) || localStorage.getItem("kit_theme");
      if (THEMES[saved]) document.documentElement.setAttribute("data-theme", saved);
    } catch (_) {}
    syncThemeButtons();
    initMobileSidebar();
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

  function openPanel(idOrEl) {
    const el = typeof idOrEl === "string" ? document.getElementById(idOrEl) : idOrEl;
    if (!el) return;
    if (el.tagName === "DETAILS") el.open = true;
    else el.classList.remove("hidden");
    try { el.scrollIntoView({ behavior: "smooth", block: "nearest" }); } catch (_) {}
    const input = el.querySelector("input:not([type=hidden]):not([disabled]), textarea:not([disabled]), select:not([disabled])");
    if (input) setTimeout(function () { input.focus(); }, 20);
  }

  function closePanel(idOrEl) {
    const el = typeof idOrEl === "string" ? document.getElementById(idOrEl) : idOrEl;
    if (!el) return;
    if (el.tagName === "DETAILS") el.open = false;
    else el.classList.add("hidden");
  }

  function confirmInline(btn, confirmLabel, onConfirm) {
    if (!btn) return;
    if (btn.dataset.kitArmed === "1") {
      clearTimeout(btn._kitArmTimer);
      delete btn.dataset.kitArmed;
      if (btn.dataset.kitOrigText !== undefined) btn.textContent = btn.dataset.kitOrigText;
      if (btn.dataset.kitOrigClass !== undefined) btn.className = btn.dataset.kitOrigClass;
      onConfirm();
      return;
    }
    btn.dataset.kitArmed = "1";
    btn.dataset.kitOrigText = btn.textContent;
    btn.dataset.kitOrigClass = btn.className;
    btn.textContent = confirmLabel || "Confirm?";
    btn.classList.remove("ghost", "ghost-danger");
    btn.classList.add("danger");
    clearTimeout(btn._kitArmTimer);
    btn._kitArmTimer = setTimeout(function () {
      if (btn.dataset.kitArmed !== "1") return;
      delete btn.dataset.kitArmed;
      btn.textContent = btn.dataset.kitOrigText || "";
      btn.className = btn.dataset.kitOrigClass || btn.className;
    }, 4000);
  }

  function initShortcuts(opts) {
    const cfg = opts || {};
    if (document._kitShortcutsBound) return;
    document._kitShortcutsBound = true;
    document.addEventListener("keydown", function (ev) {
      const t = ev.target;
      const inField = t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.tagName === "SELECT" || t.isContentEditable);
      if (ev.key === "Escape") {
        if (inField) {
          t.blur();
        }
        const openPanels = document.querySelectorAll("details.panel[data-closable][open]");
        openPanels.forEach(function (p) { p.open = false; });
        if (typeof cfg.onEscape === "function") cfg.onEscape();
        return;
      }
      if (inField || ev.ctrlKey || ev.metaKey || ev.altKey) return;
      if (ev.key === "/") {
        const inputs = document.querySelectorAll("input[data-shortcut-search], input[type='search']");
        for (let i = 0; i < inputs.length; i++) {
          if (inputs[i].offsetParent !== null) {
            ev.preventDefault();
            inputs[i].focus();
            inputs[i].select();
            return;
          }
        }
      } else if ((ev.key === "r" || ev.key === "R") && typeof cfg.onRefresh === "function") {
        ev.preventDefault();
        cfg.onRefresh();
      }
    });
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
    initMobileSidebar: initMobileSidebar,
    renderSuiteLinks: renderSuiteLinks,
    openPanel: openPanel,
    closePanel: closePanel,
    confirmInline: confirmInline,
    initShortcuts: initShortcuts,
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", initMobileSidebar);
  } else {
    initMobileSidebar();
  }
})(window);
