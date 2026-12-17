/* OxEarth — Studio Obsidian interactions */
(function () {
  "use strict";

  var STORAGE_KEY = "oxearth-theme";
  var reducedMotionQuery = window.matchMedia("(prefers-reduced-motion: reduce)");
  var activeScenarioKey = "parallel";
  var cancelActiveFlight = null;

  var ORB_STATES = {
    idle: {
      index: "01",
      label: "Idle",
      title: "Ready when you are.",
      desc: "Rests quietly at the edge of your screen until you call it.",
      cue: "Press ⌥Space, hold Right Option, or say “Hey Earth”.",
      visual: "Calm emerald glass with a thin gold meridian ring."
    },
    listening: {
      index: "02",
      label: "Listening",
      title: "Hearing you out.",
      desc: "Hold Right Option and talk for as long as you need. Nothing is cut off mid-sentence, and releasing the key sends your request.",
      cue: "Speak normally, or type in the pill instead.",
      visual: "Soft mint rings that pulse with your voice."
    },
    thinking: {
      index: "03",
      label: "Thinking",
      title: "Planning the next step.",
      desc: "Reads the screen and your live Chrome or Edge tab, then picks the most direct path through your apps.",
      cue: "Esc×2 stops everything at any moment.",
      visual: "Deep sapphire glass with a slow dashed orbit."
    },
    working: {
      index: "04",
      label: "Working",
      title: "Working beside you.",
      desc: "Glides across the task as each step completes and checks the result before moving on. Your cursor never moves.",
      cue: "Keep using your Mac. Esc×2 stops everything.",
      visual: "A dotted gold orbit with a smooth glide."
    },
    confirm: {
      index: "05",
      label: "Confirm",
      title: "Waiting for your okay.",
      desc: "Holds before sending messages, buying, deleting, or running terminal commands. The approval is single-use.",
      cue: "Allow Now unlocks after a brief pause. Esc declines.",
      visual: "Warm amber glass with a steady hold halo."
    },
    error: {
      index: "06",
      label: "Error",
      title: "Needs your attention.",
      desc: "Stops clearly and says what could not be finished instead of guessing or failing silently.",
      cue: "Open the menu-bar popover to retry or adjust the request.",
      visual: "Crimson glass with a brief shake."
    },
    done: {
      index: "07",
      label: "Done",
      title: "Finished and verified.",
      desc: "Settles with a calm checkmark once the final screen matches what you asked for.",
      cue: "Returns to Idle on its own a few seconds later.",
      visual: "Bright emerald glow with a completion check."
    }
  };

  var SCENARIOS = {
    parallel: {
      prompt: "“Check San Francisco weather in my Work Chrome profile, and put today’s agenda in Notes.”",
      status: "2 orbits · Running",
      a: {
        title: "Google Chrome · Work profile",
        ctx: "Orbit A",
        heading: "San Francisco · 64°F, mostly sunny",
        lines: [["High 67° · Low 55°", "Verified"], ["Light evening breeze, low chance of rain", "Verified"]]
      },
      b: {
        title: "Notes · Today",
        ctx: "Orbit B",
        heading: "Thursday · 3 meetings",
        lines: [["10:00 Design critique", "Added"], ["13:30 Readiness sync", "Added"], ["16:00 Studio review", "Writing…"]]
      },
      laneA: { name: "Orbit A · Chrome", steps: [["Switched to the Work profile", "done"], ["Read today’s forecast from the live tab", "done"]] },
      laneB: { name: "Orbit B · Notes", steps: [["Opened today’s note", "done"], ["Writing the agenda", "active"]] },
      ledgerState: "2 orbits running",
      orbs: ["a", "b"],
      confirm: { title: "Send today’s agenda note?", previewTitle: "Mail · Draft to Design Team", previewSub: "Subject: Thursday agenda" }
    },
    tabs: {
      prompt: "“In my Work Chrome profile, find the cheapest direct flight to Lisbon on Friday.”",
      status: "Live tab · Running",
      a: {
        title: "Google Chrome · Work profile",
        ctx: "Live tab",
        heading: "Flights · Lisbon · Friday",
        lines: [["Direct · 07:40 → 10:05", "$412"], ["Direct · 13:15 → 15:40", "$438"], ["Cheapest direct flight", "Selected"]]
      },
      b: {
        title: "Chrome · Open tabs",
        ctx: "Your tabs",
        heading: "Only the tab it needs",
        lines: [["Flights · Lisbon", "In use"], ["Team docs", "Untouched"], ["Mail", "Untouched"]]
      },
      laneA: { name: "Orbit A · Live tab", steps: [["Attached to your signed-in Work profile", "done"], ["Read the results at the page level", "done"], ["Comparing direct flights by price", "active"]] },
      laneB: { name: "Your other tabs", steps: [["Left exactly as you had them", "done"]] },
      ledgerState: "1 orbit running",
      orbs: ["a"],
      confirm: { title: "Book this flight?", previewTitle: "Chrome · Checkout", previewSub: "Lisbon · Friday 07:40 · $412" }
    },
    watch: {
      prompt: "“Watch my video export and tell me when it’s done.”",
      status: "Watching · 0 tokens used",
      a: {
        title: "Final Cut Pro · Export",
        ctx: "Watching",
        heading: "Project Film.mov · 78%",
        lines: [["Rendering the 4K master", "78%"], ["Audio mix and captions", "Queued"]]
      },
      b: {
        title: "Local watch",
        ctx: "On your Mac",
        heading: "0 tokens while you wait",
        lines: [["Screen compared locally", "18 checks"], ["Model calls so far", "0"], ["Next check", "in 5 s"]]
      },
      laneA: { name: "Watch · Export window", steps: [["Started a quiet local watch", "done"], ["Comparing the window every few seconds", "active"]] },
      laneB: { name: "Your model", steps: [["Asleep until something really changes", "done"]] },
      ledgerState: "Watching · 0 tokens",
      orbs: ["a"],
      confirm: { title: "Share the finished export?", previewTitle: "Mail · Draft to Client Review", previewSub: "Subject: Project Film 4K master is ready" }
    },
    guide: {
      prompt: "“Show me how to turn on Night Shift.”",
      status: "Guide mode · Waiting for you",
      a: {
        title: "System Settings · Displays",
        ctx: "Guide mode",
        heading: "Displays",
        lines: [["Resolution", "Default"], ["Night Shift…", "← here"], ["True Tone", "On"]]
      },
      b: {
        title: "OxEarth · Guide",
        ctx: "Step 2 of 3",
        heading: "Click “Night Shift…”",
        lines: [["Highlighted for you", "Pointer on"], ["It won’t click. Your turn.", "Waiting"]]
      },
      laneA: { name: "Guide · Step by step", steps: [["Opened System Settings to Displays", "done"], ["Highlighted “Night Shift…”", "active"], ["Next: choose a schedule (waits for you)", "pending"]] },
      laneB: { name: "Your cursor", steps: [["Stays with you the whole time", "done"]] },
      ledgerState: "Step 2 of 3 · Waiting",
      orbs: ["a"],
      confirm: { title: "Apply the Night Shift schedule?", previewTitle: "System Settings · Displays", previewSub: "In Guide mode you click. This shows what Drive mode asks." }
    }
  };

  /* 1. Pause animations when the tab is hidden */
  function initVisibilityPause() {
    function sync() {
      if (document.hidden) {
        document.documentElement.setAttribute("data-paused", "true");
        if (typeof cancelActiveFlight === "function") cancelActiveFlight();
      } else {
        document.documentElement.removeAttribute("data-paused");
      }
    }
    document.addEventListener("visibilitychange", sync);
    sync();
  }

  function initImageDecode() {
    var imgs = document.querySelectorAll("img");
    for (var i = 0; i < imgs.length; i++) {
      (function (img) {
        function decode() {
          if (typeof img.decode === "function") img.decode().catch(function () {});
        }
        if (img.complete && img.naturalWidth > 0) decode();
        img.addEventListener("load", decode);
      })(imgs[i]);
    }
  }

  /* 2. Theme (Light default / Dusk) */
  function syncThemeImages(theme) {
    var imgs = document.querySelectorAll("img[data-light-src][data-dark-src]");
    for (var i = 0; i < imgs.length; i++) {
      var img = imgs[i];
      var next = theme === "dusk" ? img.getAttribute("data-dark-src") : img.getAttribute("data-light-src");
      if (next && img.getAttribute("src") !== next) img.setAttribute("src", next);
    }
  }

  function applyTheme(theme) {
    var resolved = theme === "dusk" ? "dusk" : "light";
    document.documentElement.setAttribute("data-theme", resolved);
    var toggles = document.querySelectorAll("[data-theme-toggle]");
    for (var i = 0; i < toggles.length; i++) {
      var btn = toggles[i];
      var label = btn.querySelector("[data-theme-label]");
      if (label) label.textContent = "Dusk";
      btn.setAttribute("aria-label", "Toggle Dusk theme");
      btn.setAttribute("aria-pressed", resolved === "dusk" ? "true" : "false");
    }
    syncThemeImages(resolved);
  }

  function initTheme() {
    var saved = "light";
    try {
      var stored = window.localStorage.getItem(STORAGE_KEY);
      if (stored === "dusk" || stored === "light") saved = stored;
    } catch (_) {
      saved = "light";
    }
    applyTheme(saved);

    var toggles = document.querySelectorAll("[data-theme-toggle]");
    for (var i = 0; i < toggles.length; i++) {
      toggles[i].addEventListener("click", function () {
        var next = document.documentElement.getAttribute("data-theme") === "dusk" ? "light" : "dusk";
        applyTheme(next);
        try {
          window.localStorage.setItem(STORAGE_KEY, next);
        } catch (_) {
          /* private mode: ignore */
        }
      });
    }
  }

  /* 3. Mobile disclosure navigation */
  function initMobileNav() {
    var btn = document.getElementById("mobile-nav-btn");
    var drawer = document.getElementById("mobile-nav-drawer");
    var masthead = document.querySelector(".masthead");
    if (!btn || !drawer) return;

    function setOpen(open, restoreFocus) {
      btn.setAttribute("aria-expanded", open ? "true" : "false");
      btn.textContent = open ? "Close" : "Menu";
      if (open) {
        drawer.removeAttribute("hidden");
      } else {
        drawer.setAttribute("hidden", "");
        if (restoreFocus) btn.focus();
      }
    }

    btn.addEventListener("click", function () {
      setOpen(btn.getAttribute("aria-expanded") !== "true", false);
    });

    document.addEventListener("keydown", function (ev) {
      if (ev.key === "Escape" && btn.getAttribute("aria-expanded") === "true") setOpen(false, true);
    });

    document.addEventListener("click", function (ev) {
      if (btn.getAttribute("aria-expanded") !== "true") return;
      if (masthead && !masthead.contains(ev.target)) setOpen(false, false);
    });

    var links = drawer.querySelectorAll("a");
    for (var i = 0; i < links.length; i++) {
      links[i].addEventListener("click", function () {
        setOpen(false, false);
      });
    }

    var wide = window.matchMedia("(min-width: 1240px)");
    function handleWide(e) {
      if (e.matches && btn.getAttribute("aria-expanded") === "true") setOpen(false, false);
    }
    if (typeof wide.addEventListener === "function") wide.addEventListener("change", handleWide);
  }

  /* 4. Roving-tabindex ARIA tablist helper */
  function wireRovingTabs(tabNodes, onSelect) {
    var tabs = Array.prototype.slice.call(tabNodes);
    if (!tabs.length) return;

    function activate(idx, moveFocus) {
      var bounded = (idx + tabs.length) % tabs.length;
      for (var i = 0; i < tabs.length; i++) {
        var selected = i === bounded;
        tabs[i].setAttribute("aria-selected", selected ? "true" : "false");
        tabs[i].setAttribute("tabindex", selected ? "0" : "-1");
      }
      if (moveFocus) tabs[bounded].focus();
      onSelect(tabs[bounded], bounded);
    }

    tabs.forEach(function (tab, index) {
      tab.setAttribute("tabindex", tab.getAttribute("aria-selected") === "true" ? "0" : "-1");
      tab.addEventListener("click", function () {
        activate(index, false);
      });
      tab.addEventListener("keydown", function (ev) {
        if (ev.key === "ArrowRight" || ev.key === "ArrowDown") {
          ev.preventDefault();
          activate(index + 1, true);
        } else if (ev.key === "ArrowLeft" || ev.key === "ArrowUp") {
          ev.preventDefault();
          activate(index - 1, true);
        } else if (ev.key === "Home") {
          ev.preventDefault();
          activate(0, true);
        } else if (ev.key === "End") {
          ev.preventDefault();
          activate(tabs.length - 1, true);
        }
      });
    });
  }

  /* 5. Parallel Orbit desktop demo + orb flight choreography */
  function initWorkspaceStage() {
    var arena = document.getElementById("stage-arena");
    var promptBar = document.getElementById("stage-prompt-bar");
    var flightSvg = document.getElementById("flight-svg");
    var scenarioTabs = document.querySelectorAll("[data-scenario]");
    if (!arena || !promptBar || !flightSvg || !scenarioTabs.length) return;

    var flights = {
      a: {
        dock: document.getElementById("orb-dock-a"),
        actor: document.getElementById("stage-orb-actor"),
        path: document.getElementById("flight-path"),
        trail: document.getElementById("flight-trail"),
        bend: -1,
        curve: null,
        frame: null
      },
      b: {
        dock: document.getElementById("orb-dock-b"),
        actor: document.getElementById("stage-orb-actor-b"),
        path: document.getElementById("flight-path-b"),
        trail: document.getElementById("flight-trail-b"),
        bend: 1,
        curve: null,
        frame: null
      }
    };
    if (!flights.a.dock || !flights.a.actor || !flights.a.path) return;

    var activeOrbs = ["a", "b"];
    var resizeRaf = null;

    function byId(id) { return document.getElementById(id); }
    function setText(id, value) {
      var el = byId(id);
      if (el) el.textContent = value;
    }

    function computeCurve(f, startOffset) {
      var arenaRect = arena.getBoundingClientRect();
      if (arenaRect.width <= 0 || arenaRect.height <= 0 || !f.dock) return null;
      var w = Math.round(arenaRect.width);
      var h = Math.round(arenaRect.height);
      var startRect = promptBar.getBoundingClientRect();
      var dockRect = f.dock.getBoundingClientRect();

      var x1 = Math.max(24, Math.min(w - 24, startRect.left - arenaRect.left + 74 + startOffset));
      var y1 = Math.max(24, Math.min(h - 24, startRect.top - arenaRect.top + 6));
      var x2 = Math.max(24, Math.min(w - 24, dockRect.left - arenaRect.left + dockRect.width / 2));
      var y2 = Math.max(24, Math.min(h - 24, dockRect.top - arenaRect.top + dockRect.height / 2));
      var cx = Math.max(24, Math.min(w - 24, (x1 + x2) / 2 + f.bend * Math.min(90, Math.abs(x2 - x1) * 0.35 + 30)));
      var cy = Math.max(24, Math.min(h - 24, (y1 + y2) / 2));

      f.curve = { x1: x1, y1: y1, cx: cx, cy: cy, x2: x2, y2: y2 };
      var d = "M " + x1.toFixed(1) + " " + y1.toFixed(1) + " Q " + cx.toFixed(1) + " " + cy.toFixed(1) + " " + x2.toFixed(1) + " " + y2.toFixed(1);
      f.path.setAttribute("d", d);
      if (f.trail) f.trail.setAttribute("d", d);
      return { w: w, h: h };
    }

    function computeAll() {
      var size = computeCurve(flights.a, 0);
      computeCurve(flights.b, 44);
      if (size) flightSvg.setAttribute("viewBox", "0 0 " + size.w + " " + size.h);
      return size;
    }

    function placeAt(f, t) {
      var c = f.curve;
      if (!c || !f.actor) return;
      var inv = 1 - t;
      var px = inv * inv * c.x1 + 2 * inv * t * c.cx + t * t * c.x2;
      var py = inv * inv * c.y1 + 2 * inv * t * c.cy + t * t * c.y2;
      f.actor.style.transform = "translate3d(" + px.toFixed(1) + "px, " + py.toFixed(1) + "px, 0)";
    }

    function setOrbVisibility() {
      ["a", "b"].forEach(function (key) {
        var on = activeOrbs.indexOf(key) !== -1;
        var f = flights[key];
        if (f.actor) f.actor.style.display = on ? "" : "none";
        if (f.path) f.path.setAttribute("visibility", on ? "visible" : "hidden");
        if (f.trail) f.trail.setAttribute("visibility", on ? "visible" : "hidden");
      });
    }

    function arrivalPulse(f) {
      if (reducedMotionQuery.matches || !f.dock) return;
      f.dock.classList.remove("focus-arrived");
      void f.dock.offsetWidth;
      f.dock.classList.add("focus-arrived");
    }

    function stopFlights(snap) {
      ["a", "b"].forEach(function (key) {
        var f = flights[key];
        if (f.frame !== null) {
          window.cancelAnimationFrame(f.frame);
          f.frame = null;
        }
        if (f.trail) f.trail.setAttribute("stroke-opacity", "0");
        if (f.path) f.path.setAttribute("stroke-opacity", "0");
        if (snap) placeAt(f, 1);
      });
    }
    cancelActiveFlight = function () { stopFlights(true); };

    function flyOne(f, delay) {
      if (!f.curve) return;
      var total = 0;
      if (f.trail && typeof f.trail.getTotalLength === "function") {
        total = f.trail.getTotalLength();
        f.trail.style.strokeDasharray = total.toFixed(1);
        f.trail.style.strokeDashoffset = total.toFixed(1);
        f.trail.setAttribute("stroke-opacity", "0.8");
      }
      f.path.setAttribute("stroke-opacity", "0.45");
      var start = null;
      var duration = 720;
      function tick(ts) {
        if (document.hidden) { cancelActiveFlight(); return; }
        if (start === null) start = ts + delay;
        var raw = Math.max(0, Math.min(1, (ts - start) / duration));
        var eased = 1 - Math.pow(1 - raw, 3);
        placeAt(f, eased);
        if (f.trail && total > 0) {
          f.trail.style.strokeDashoffset = ((1 - Math.min(1, eased * 1.18)) * total).toFixed(1);
          if (raw > 0.78) f.trail.setAttribute("stroke-opacity", (0.8 * Math.max(0, 1 - (raw - 0.78) / 0.22)).toFixed(2));
        }
        if (raw < 1) {
          f.frame = window.requestAnimationFrame(tick);
        } else {
          f.frame = null;
          if (f.trail) f.trail.setAttribute("stroke-opacity", "0");
          f.path.setAttribute("stroke-opacity", "0");
          arrivalPulse(f);
        }
      }
      placeAt(f, 0);
      f.frame = window.requestAnimationFrame(tick);
    }

    function animateFlights() {
      stopFlights(false);
      if (!computeAll()) return;
      if (reducedMotionQuery.matches || document.hidden) {
        stopFlights(true);
        return;
      }
      activeOrbs.forEach(function (key, i) { flyOne(flights[key], i * 140); });
    }

    function fillLines(id, rows) {
      var ul = byId(id);
      if (!ul) return;
      ul.textContent = "";
      rows.forEach(function (row) {
        var li = document.createElement("li");
        var main = document.createElement("span");
        main.textContent = row[0];
        var meta = document.createElement("em");
        meta.textContent = row[1];
        li.appendChild(main);
        li.appendChild(meta);
        ul.appendChild(li);
      });
    }

    function fillSteps(id, steps, animate) {
      var ol = byId(id);
      if (!ol) return;
      ol.textContent = "";
      steps.forEach(function (step, i) {
        var li = document.createElement("li");
        li.className = "ledger-step is-" + step[1] + (animate && !reducedMotionQuery.matches ? " is-stagger" : "");
        if (step[1] === "active") li.setAttribute("aria-current", "step");
        li.style.setProperty("--step-i", String(i));
        var idx = document.createElement("span");
        idx.className = "ledger-step-idx";
        idx.textContent = "0" + (i + 1);
        var txt = document.createElement("span");
        txt.textContent = step[0];
        li.appendChild(idx);
        li.appendChild(txt);
        ol.appendChild(li);
      });
    }

    function renderScenario(key, animate) {
      var data = SCENARIOS[key];
      if (!data) return;
      activeScenarioKey = key;
      activeOrbs = data.orbs.slice();
      arena.setAttribute("aria-labelledby", "tab-scenario-" + key);

      setText("stage-prompt-text", data.prompt);
      setText("stage-status-text", data.status);
      setText("ws-title", data.a.title);
      setText("ws-context", data.a.ctx);
      setText("ws-doc-heading", data.a.heading);
      fillLines("ws-lines", data.a.lines);
      setText("ws-title-b", data.b.title);
      setText("ws-context-b", data.b.ctx);
      setText("ws-doc-heading-b", data.b.heading);
      fillLines("ws-lines-b", data.b.lines);
      setText("lane-a-name", data.laneA.name);
      setText("lane-b-name", data.laneB.name);
      fillSteps("ledger-steps-a", data.laneA.steps, animate);
      fillSteps("ledger-steps-b", data.laneB.steps, animate);
      setText("ledger-state", data.ledgerState);
      setText("ledger-feedback", "");
      setOrbVisibility();

      window.requestAnimationFrame(function () {
        if (animate) {
          animateFlights();
        } else {
          computeAll();
          stopFlights(true);
        }
      });
    }

    wireRovingTabs(scenarioTabs, function (tab) {
      renderScenario(tab.getAttribute("data-scenario"), true);
    });

    if (typeof window.ResizeObserver === "function") {
      new window.ResizeObserver(function () {
        if (resizeRaf !== null) return;
        resizeRaf = window.requestAnimationFrame(function () {
          resizeRaf = null;
          computeAll();
          if (flights.a.frame === null && flights.b.frame === null) {
            placeAt(flights.a, 1);
            placeAt(flights.b, 1);
          }
        });
      }).observe(arena);
    }

    if (document.fonts && document.fonts.ready) {
      document.fonts.ready.then(function () {
        computeAll();
        if (flights.a.frame === null && flights.b.frame === null) {
          placeAt(flights.a, 1);
          placeAt(flights.b, 1);
        }
      });
    }

    renderScenario("parallel", false);
  }

  /* 6. Native <dialog> approval pause preview */
  function initConfirmDialog() {
    var trigger = document.getElementById("btn-trigger-confirm");
    var dialog = document.getElementById("confirm-dialog");
    var btnCancel = document.getElementById("btn-confirm-cancel");
    var btnAllow = document.getElementById("btn-confirm-allow");
    var guardNote = document.getElementById("confirm-guard-note");
    var feedback = document.getElementById("ledger-feedback");
    if (!trigger || !dialog || !btnCancel || !btnAllow) return;

    var guardTimer = null;
    function clearGuard() {
      if (guardTimer !== null) {
        window.clearTimeout(guardTimer);
        guardTimer = null;
      }
    }

    function openConfirm() {
      clearGuard();
      var data = SCENARIOS[activeScenarioKey];
      if (data && data.confirm) {
        var t = document.getElementById("confirm-dialog-title");
        var pt = document.getElementById("confirm-preview-title");
        var ps = document.getElementById("confirm-preview-sub");
        if (t) t.textContent = data.confirm.title;
        if (pt) pt.textContent = data.confirm.previewTitle;
        if (ps) ps.textContent = data.confirm.previewSub;
      }
      btnAllow.disabled = true;
      if (guardNote) guardNote.textContent = "Pausing briefly before Allow Now unlocks…";
      if (typeof dialog.showModal === "function") dialog.showModal();
      else dialog.setAttribute("open", "");
      btnCancel.focus();
      guardTimer = window.setTimeout(function () {
        btnAllow.disabled = false;
        if (guardNote) guardNote.textContent = "Ready. Press Escape or Cancel to decline.";
        guardTimer = null;
      }, 520);
    }

    function finish(message) {
      clearGuard();
      if (dialog.open) {
        if (typeof dialog.close === "function") dialog.close();
        else dialog.removeAttribute("open");
      }
      if (feedback && message) feedback.textContent = message;
      trigger.focus();
    }

    trigger.addEventListener("click", openConfirm);
    btnCancel.addEventListener("click", function () { finish("Canceled. Nothing was sent."); });
    btnAllow.addEventListener("click", function () {
      if (!btnAllow.disabled) finish("Approved. Continuing your task.");
    });
    dialog.addEventListener("cancel", function (ev) {
      ev.preventDefault();
      finish("Canceled. Nothing was sent.");
    });
    dialog.addEventListener("click", function (ev) {
      if (ev.target === dialog) finish("Canceled. Nothing was sent.");
    });
  }

  /* 7. Seven Meridian Orb states */
  function initOrbPlayground() {
    var host = document.getElementById("orb-playground-host");
    var badge = document.getElementById("orb-state-badge");
    var panel = document.getElementById("orb-state-panel");
    var title = document.getElementById("orb-spec-title");
    var desc = document.getElementById("orb-spec-desc");
    var cue = document.getElementById("orb-spec-cue");
    var visual = document.getElementById("orb-spec-visual");
    var tabs = document.querySelectorAll("[data-orb-state]");
    if (!host || !badge || !tabs.length) return;

    function render(stateKey) {
      var spec = ORB_STATES[stateKey];
      if (!spec) return;
      host.setAttribute("data-state", stateKey);
      badge.textContent = spec.index + " · " + spec.label;
      if (panel) panel.setAttribute("aria-labelledby", "tab-orb-" + stateKey);
      if (title) title.textContent = spec.title;
      if (desc) desc.textContent = spec.desc;
      if (cue) cue.textContent = spec.cue;
      if (visual) visual.textContent = spec.visual;
    }

    wireRovingTabs(tabs, function (tab) {
      render(tab.getAttribute("data-orb-state"));
    });
    render(host.getAttribute("data-state") || "working");
  }

  /* 8. Copy buttons with fallback and polite announcer */
  function legacyCopy(text) {
    var prev = document.activeElement;
    var ta = document.createElement("textarea");
    try {
      ta.value = text;
      ta.setAttribute("readonly", "");
      ta.className = "copy-fallback";
      document.body.appendChild(ta);
      ta.select();
      return document.execCommand("copy");
    } catch (_) {
      return false;
    } finally {
      ta.remove();
      if (prev && typeof prev.focus === "function") prev.focus({ preventScroll: true });
    }
  }

  function initCopyButtons() {
    var buttons = document.querySelectorAll("[data-copy]");
    var live = document.getElementById("copy-live-status");
    if (!buttons.length) return;

    Array.prototype.forEach.call(buttons, function (btn) {
      var status = btn.nextElementSibling;
      var timer = null;

      function announce(msg) {
        if (!live) return;
        live.textContent = "";
        window.requestAnimationFrame(function () { live.textContent = msg; });
      }

      function flash(label, state, msg) {
        if (timer !== null) window.clearTimeout(timer);
        if (status) {
          status.textContent = label;
          status.setAttribute("data-copy-state", state);
          status.hidden = false;
        }
        if (msg) announce(msg);
        timer = window.setTimeout(function () {
          if (status) {
            status.hidden = true;
            status.textContent = "";
            status.removeAttribute("data-copy-state");
          }
          timer = null;
        }, 2200);
      }

      btn.addEventListener("click", function () {
        var text = btn.getAttribute("data-copy") || "";
        var what = (btn.getAttribute("aria-label") || "command").replace(/^Copy\s+/, "");

        function fallback() {
          if (legacyCopy(text)) flash("Copied", "ok", "Copied: " + what);
          else flash("Copy failed", "err", "Copy failed for " + what);
        }

        if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
          navigator.clipboard.writeText(text).then(function () { flash("Copied", "ok", "Copied: " + what); }, fallback);
        } else {
          fallback();
        }
      });
    });
  }

  initVisibilityPause();
  initImageDecode();
  initTheme();
  initMobileNav();
  initWorkspaceStage();
  initConfirmDialog();
  initOrbPlayground();
  initCopyButtons();
})();
