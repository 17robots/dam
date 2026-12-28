// Documentation site client behaviors:
//   - 3-way theme toggle (Light / Warm / Dark)
//   - Persistent sidebar collapse & mobile drawer
//   - Hero code tab switcher (optional data-cmd / data-out updates)
//   - Reading progress bar, copy buttons, keyboard prev/next navigation
//   - Command-palette search modal (Cmd/Ctrl+K or /) over search.json
(function () {
  "use strict";
  var doc = document;
  var root = doc.documentElement;
  var base = root.getAttribute("data-root") || "";

  function copyText(str, onDone) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(str).then(onDone, function () {});
      return;
    }
    try {
      var ta = doc.createElement("textarea");
      ta.value = str;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      doc.body.appendChild(ta);
      ta.select();
      doc.execCommand("copy");
      doc.body.removeChild(ta);
      onDone();
    } catch (e) {}
  }

  // 3-way theme cycle
  var themes = ["light", "warm", "dark"];
  var themeLabels = { light: "Light", warm: "Warm", dark: "Dark" };
  var themeToggle = doc.querySelector(".theme");
  function currentTheme() {
    if (root.dataset.theme && themes.indexOf(root.dataset.theme) >= 0) return root.dataset.theme;
    return matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }
  function syncThemeButton() {
    if (!themeToggle) return;
    var cur = currentTheme();
    themeToggle.dataset.activeTheme = cur;
    themeToggle.title = "Theme: " + themeLabels[cur] + " (click to cycle Light / Warm / Dark)";
  }
  if (themeToggle) {
    syncThemeButton();
    themeToggle.addEventListener("click", function () {
      var cur = currentTheme();
      var next = themes[(themes.indexOf(cur) + 1) % themes.length];
      root.dataset.theme = next;
      syncThemeButton();
      try { localStorage.setItem("dcf-theme", next); } catch (e) {}
    });
  }

  // Adapt shortcut key hint for non-macOS platforms
  var kbdHint = doc.querySelector(".search-kbd");
  if (kbdHint && navigator.platform && !/Mac|iPhone|iPad/i.test(navigator.platform)) {
    kbdHint.textContent = "Ctrl K";
  }

  // Hero code tab switcher (optional data-cmd / data-out updates hero terminal strip)
  var heroTabs = Array.prototype.slice.call(doc.querySelectorAll(".hero-tab"));
  var heroPanes = Array.prototype.slice.call(doc.querySelectorAll(".hero-pane"));
  var termCmd = doc.getElementById("hero-term-cmd");
  var termOut = doc.getElementById("hero-term-out");
  heroTabs.forEach(function (tab) {
    tab.addEventListener("click", function () {
      var key = tab.getAttribute("data-tab");
      heroTabs.forEach(function (t) {
        var on = t === tab;
        t.classList.toggle("active", on);
        t.setAttribute("aria-selected", String(on));
      });
      heroPanes.forEach(function (pane) {
        pane.hidden = pane.getAttribute("data-pane") !== key;
      });
      if (termCmd && tab.getAttribute("data-cmd")) termCmd.textContent = tab.getAttribute("data-cmd");
      if (termOut && tab.getAttribute("data-out")) termOut.textContent = tab.getAttribute("data-out");
    });
  });

  // Sidebar toggle
  var menu = doc.querySelector(".menu");
  var narrow = function () { return matchMedia("(max-width: 58rem)").matches; };
  function drawer(open) {
    doc.body.classList.toggle("nav-open", open);
    if (menu) menu.setAttribute("aria-expanded", String(open));
  }
  if (menu) {
    if (!narrow() && root.classList.contains("side-collapsed")) menu.setAttribute("aria-expanded", "false");
    menu.addEventListener("click", function () {
      if (narrow()) drawer(!doc.body.classList.contains("nav-open"));
      else {
        var collapsed = root.classList.toggle("side-collapsed");
        menu.setAttribute("aria-expanded", String(!collapsed));
        try { localStorage.setItem("dcf-side", collapsed ? "1" : "0"); } catch (e) {}
      }
    });
  }
  doc.addEventListener("click", function (event) {
    if (doc.body.classList.contains("nav-open") && !event.target.closest(".sidebar, .menu")) drawer(false);
  });

  // Non-sidebar mobile navigation (<details class="mobile-nav">)
  var mobileNav = doc.querySelector(".mobile-nav");
  if (mobileNav) {
    doc.addEventListener("click", function (event) {
      if (mobileNav.open && !event.target.closest(".mobile-nav")) mobileNav.open = false;
    });
    mobileNav.addEventListener("click", function (event) {
      if (event.target.closest(".mobile-nav-panel a")) mobileNav.open = false;
    });
  }

  // Reading progress bar
  var progressBar = doc.getElementById("dcf-progress");
  if (progressBar) {
    var progScheduled = false;
    var updateProgress = function () {
      progScheduled = false;
      var max = doc.documentElement.scrollHeight - window.innerHeight;
      var ratio = max > 0 ? Math.min(1, Math.max(0, window.scrollY / max)) : 0;
      progressBar.style.transform = "scaleX(" + ratio.toFixed(4) + ")";
    };
    addEventListener("scroll", function () {
      if (!progScheduled) { progScheduled = true; requestAnimationFrame(updateProgress); }
    }, { passive: true });
    addEventListener("resize", updateProgress, { passive: true });
    updateProgress();
  }

  // Copy buttons (install box & code blocks)
  doc.querySelectorAll(".install-copy").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var target = doc.getElementById(btn.getAttribute("data-copy-target"));
      if (!target) return;
      copyText(target.textContent.trim(), function () {
        btn.textContent = "Copied";
        btn.classList.add("done");
        setTimeout(function () { btn.textContent = "Copy"; btn.classList.remove("done"); }, 1500);
      });
    });
  });

  doc.querySelectorAll(".code").forEach(function (block) {
    var button = doc.createElement("button");
    button.type = "button";
    button.className = "copy";
    button.textContent = "Copy";
    button.addEventListener("click", function () {
      var codeEl = block.querySelector("code");
      if (!codeEl) return;
      copyText(codeEl.textContent, function () {
        button.textContent = "Copied";
        button.classList.add("done");
        setTimeout(function () { button.textContent = "Copy"; button.classList.remove("done"); }, 1500);
      });
    });
    block.appendChild(button);
  });

  // Active TOC tracking
  var links = {};
  doc.querySelectorAll(".toc a").forEach(function (a) { links[a.getAttribute("href").slice(1)] = a; });
  var headings = Array.prototype.filter.call(doc.querySelectorAll(".doc h2[id], .doc h3[id]"), function (h) { return links[h.id]; });
  var active = null;
  function track() {
    var line = 108, found = headings[0];
    for (var i = 0; i < headings.length; i++) {
      if (headings[i].getBoundingClientRect().top < line) found = headings[i]; else break;
    }
    var link = found && links[found.id];
    if (link === active) return;
    if (active) active.classList.remove("active");
    if (link) link.classList.add("active");
    active = link;
  }
  if (headings.length) {
    addEventListener("scroll", track, { passive: true });
    track();
  }

  // Command palette search over search.json
  var openBtn = doc.getElementById("dcf-search-open");
  var closeBtn = doc.getElementById("dcf-search-close");
  var input = doc.getElementById("dcf-search");
  var panel = doc.getElementById("dcf-panel");
  var tabsEl = doc.getElementById("dcf-search-tabs");
  var list = doc.getElementById("dcf-results");
  var footEl = doc.getElementById("dcf-search-foot");
  if (!input || !panel || !list) return;

  var index = null, loading = null, shown = [], selected = -1, activeTab = "All";
  var tabNames = ["All"];
  var lastFocused = null;

  function load() {
    if (!loading) loading = fetch(base + "search.json").then(function (r) {
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    }).then(function (data) {
      var seen = { All: true };
      tabNames = ["All"];
      data.pages.forEach(function (p) {
        if (p[2] && !seen[p[2]]) { seen[p[2]] = true; tabNames.push(p[2]); }
      });
      index = data.entries.map(function (e) {
        var page = data.pages[e[0]];
        return {
          url: base + page[1] + (e[1] ? "#" + e[1] : ""),
          page: page[0],
          group: page[2],
          title: e[2],
          excerpt: e[3],
          key: e[2].toLowerCase(),
          text: (e[3] + " " + page[0]).toLowerCase(),
          top: !e[1],
        };
      });
    }, function (err) {
      loading = null;
      throw err;
    });
    return loading;
  }

  function score(entry, words) {
    var total = 0;
    for (var i = 0; i < words.length; i++) {
      var w = words[i];
      var at = entry.key.indexOf(w);
      if (at === 0) total += entry.key.length === w.length ? 105 : 42;
      else if (at > 0) total += /[\s.\/_-]/.test(entry.key[at - 1]) ? 34 : 16;
      else if (entry.text.indexOf(w) >= 0) total += 4;
      else return 0;
    }
    return total + (entry.top ? 8 : 0) - entry.key.length / 60;
  }

  function appendHighlighted(container, rawText, words) {
    if (!words.length || !rawText) { container.textContent = rawText; return; }
    var lower = rawText.toLowerCase();
    var pos = 0;
    while (pos < rawText.length) {
      var bestAt = -1, bestLen = 0;
      for (var i = 0; i < words.length; i++) {
        var w = words[i];
        if (!w) continue;
        var at = lower.indexOf(w, pos);
        if (at >= 0 && (bestAt < 0 || at < bestAt || (at === bestAt && w.length > bestLen))) {
          bestAt = at;
          bestLen = w.length;
        }
      }
      if (bestAt < 0) { container.appendChild(doc.createTextNode(rawText.slice(pos))); break; }
      if (bestAt > pos) container.appendChild(doc.createTextNode(rawText.slice(pos, bestAt)));
      var mark = doc.createElement("mark");
      mark.textContent = rawText.slice(bestAt, bestAt + bestLen);
      container.appendChild(mark);
      pos = bestAt + bestLen;
    }
  }

  function item(entry, words) {
    var li = doc.createElement("li"), a = doc.createElement("a");
    li.setAttribute("role", "option");
    a.href = entry.url;
    var where = doc.createElement("span");
    where.className = "where";
    var pageSpan = doc.createElement("span");
    pageSpan.textContent = entry.page === entry.title ? entry.group : entry.page;
    var badge = doc.createElement("span");
    badge.className = "badge";
    badge.textContent = entry.group;
    where.appendChild(pageSpan);
    where.appendChild(badge);
    a.appendChild(where);
    var title = doc.createElement("span");
    title.className = "title";
    appendHighlighted(title, entry.title, words);
    a.appendChild(title);
    if (entry.excerpt) {
      var ex = doc.createElement("span");
      ex.className = "excerpt";
      appendHighlighted(ex, entry.excerpt, words);
      a.appendChild(ex);
    }
    li.appendChild(a);
    return li;
  }

  function select(i) {
    if (selected >= 0 && list.children[selected]) list.children[selected].removeAttribute("aria-selected");
    selected = i;
    var li = list.children[i];
    if (li) { li.setAttribute("aria-selected", "true"); li.scrollIntoView({ block: "nearest" }); }
  }

  function renderTabs(counts) {
    if (!tabsEl) return;
    tabsEl.textContent = "";
    tabNames.forEach(function (name) {
      var n = counts[name] || 0;
      if (name !== "All" && n === 0) return;
      var b = doc.createElement("button");
      b.type = "button";
      b.setAttribute("role", "tab");
      b.setAttribute("aria-selected", String(activeTab === name));
      if (activeTab === name) b.className = "active";
      b.textContent = name + " (" + n + ")";
      b.addEventListener("mousedown", function (e) { e.preventDefault(); });
      b.addEventListener("click", function () { activeTab = name; render(); input.focus(); });
      tabsEl.appendChild(b);
    });
  }

  function render() {
    var query = input.value.trim().toLowerCase();
    list.textContent = "";
    selected = -1;
    shown = [];
    if (!index) return;

    if (!query) {
      var topPages = index.filter(function (e) { return e.top; });
      var topCounts = { All: topPages.length };
      topPages.forEach(function (e) { topCounts[e.group] = (topCounts[e.group] || 0) + 1; });
      if (activeTab !== "All" && !topCounts[activeTab]) activeTab = "All";
      renderTabs(topCounts);
      shown = topPages
        .filter(function (e) { return activeTab === "All" || e.group === activeTab; })
        .slice(0, 12);
      shown.forEach(function (e) { list.appendChild(item(e, [])); });
      if (footEl) footEl.setAttribute("data-count", shown.length + (shown.length === 1 ? " page" : " pages"));
      if (shown.length) select(0);
      return;
    }

    var words = query.split(/\s+/);
    var matched = [];
    var counts = { All: 0 };
    for (var i = 0; i < index.length; i++) {
      var s = score(index[i], words);
      if (s > 0) {
        matched.push([s, index[i]]);
        counts.All += 1;
        counts[index[i].group] = (counts[index[i].group] || 0) + 1;
      }
    }
    if (activeTab !== "All" && !counts[activeTab]) activeTab = "All";
    renderTabs(counts);
    shown = matched
      .filter(function (p) { return activeTab === "All" || p[1].group === activeTab; })
      .sort(function (a, b) { return b[0] - a[0]; })
      .slice(0, 16)
      .map(function (p) { return p[1]; });
    if (!shown.length) {
      var none = doc.createElement("li");
      none.className = "empty";
      none.textContent = "Nothing matches \u201c" + input.value.trim() + "\u201d";
      list.appendChild(none);
    }
    shown.forEach(function (e) { list.appendChild(item(e, words)); });
    if (footEl) {
      var total = counts[activeTab] || 0;
      footEl.setAttribute("data-count", total + (total === 1 ? " match" : " matches"));
    }
    if (shown.length) select(0);
  }

  function showLoadError() {
    list.textContent = "";
    var failed = doc.createElement("li");
    failed.className = "empty";
    failed.textContent = "Search requires serving the site over HTTP.";
    list.appendChild(failed);
  }

  function openSearch() {
    if (!panel.hidden) { input.focus(); input.select(); return; }
    lastFocused = doc.activeElement;
    panel.hidden = false;
    doc.body.classList.add("search-open");
    input.focus();
    input.select();
    load().then(render, showLoadError);
  }

  function closeSearch() {
    if (panel.hidden) return;
    panel.hidden = true;
    doc.body.classList.remove("search-open");
    input.blur();
    if (lastFocused && typeof lastFocused.focus === "function") lastFocused.focus();
  }

  if (openBtn) openBtn.addEventListener("click", openSearch);
  if (closeBtn) closeBtn.addEventListener("click", closeSearch);
  panel.addEventListener("click", function (event) {
    if (event.target === panel) { closeSearch(); return; }
    if (event.target.closest("#dcf-results a")) closeSearch();
  });

  input.addEventListener("input", function () {
    activeTab = "All";
    if (index) render(); else load().then(render, showLoadError);
  });
  panel.addEventListener("keydown", function (event) {
    if (event.key === "Tab") {
      var focusables = panel.querySelectorAll("input, button:not([disabled]), a[href]");
      if (focusables.length) {
        var first = focusables[0], last = focusables[focusables.length - 1];
        if (event.shiftKey && doc.activeElement === first) { event.preventDefault(); last.focus(); }
        else if (!event.shiftKey && doc.activeElement === last) { event.preventDefault(); first.focus(); }
      }
      return;
    }
    if (event.key === "ArrowDown" && shown.length) { event.preventDefault(); select((selected + 1) % shown.length); }
    else if (event.key === "ArrowUp" && shown.length) { event.preventDefault(); select((selected + shown.length - 1) % shown.length); }
    else if (event.key === "Enter" && doc.activeElement === input && shown[selected]) { event.preventDefault(); location.href = shown[selected].url; closeSearch(); }
    else if (event.key === "Escape") { event.preventDefault(); closeSearch(); }
  });

  doc.addEventListener("keydown", function (event) {
    if (event.key === "Escape" && !panel.hidden) { event.preventDefault(); closeSearch(); return; }
    if (event.key === "Escape" && doc.body.classList.contains("nav-open")) { drawer(false); return; }
    if (event.key === "Escape" && mobileNav && mobileNav.open) {
      mobileNav.open = false;
      var tog = mobileNav.querySelector("summary");
      if (tog) tog.focus();
      return;
    }
    var t = event.target;
    var typing = t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.tagName === "SELECT" || t.isContentEditable;
    if ((!typing && !event.ctrlKey && !event.metaKey && !event.altKey && (event.key === "/" || event.key === "s" || event.key === "S")) ||
        ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k")) {
      event.preventDefault();
      openSearch();
      return;
    }
    if (!typing && !event.ctrlKey && !event.metaKey && !event.altKey && !event.shiftKey && panel.hidden && !doc.body.classList.contains("nav-open")) {
      if (event.key === "ArrowLeft") { var prev = doc.querySelector(".pager .previous"); if (prev) location.href = prev.href; }
      else if (event.key === "ArrowRight") { var next = doc.querySelector(".pager .next"); if (next) location.href = next.href; }
    }
  });
})();
