(() => {
  // One-click copy buttons
  document.querySelectorAll("[data-copy]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const value = btn.getAttribute("data-copy");
      if (!value) return;

      const original = btn.textContent;
      try {
        await navigator.clipboard.writeText(value);
      } catch {
        const tmp = document.createElement("textarea");
        tmp.value = value;
        tmp.style.position = "fixed";
        tmp.style.opacity = "0";
        document.body.appendChild(tmp);
        tmp.select();
        document.execCommand("copy");
        document.body.removeChild(tmp);
      }

      btn.textContent = "Copied!";
      btn.classList.add("copied");
      setTimeout(() => {
        btn.textContent = original;
        btn.classList.remove("copied");
      }, 1500);
    });
  });

  // Persistent setup checklist checkboxes (stored locally in browser)
  const pageKey = `calzone-guide:${window.location.pathname}`;
  let saved = {};
  try {
    saved = JSON.parse(localStorage.getItem(pageKey) || "{}");
  } catch {
    saved = {};
  }

  document.querySelectorAll('input[type="checkbox"][data-check-id]').forEach((box) => {
    const id = box.getAttribute("data-check-id");
    if (!id) return;

    if (saved[id]) {
      box.checked = true;
    }

    box.addEventListener("change", () => {
      saved[id] = box.checked;
      try {
        localStorage.setItem(pageKey, JSON.stringify(saved));
      } catch {
        // Ignore storage errors in private browsing
      }
    });
  });

  // Click-to-zoom lightbox for guide screenshots
  const shots = document.querySelectorAll(".shot img");
  if (shots.length > 0) {
    const overlay = document.createElement("div");
    overlay.className = "lightbox";
    overlay.setAttribute("role", "dialog");
    overlay.setAttribute("aria-modal", "true");
    overlay.setAttribute("aria-label", "Expanded screenshot");

    const closeBtn = document.createElement("button");
    closeBtn.type = "button";
    closeBtn.className = "lightbox-close";
    closeBtn.textContent = "Close (Esc)";

    const imgEl = document.createElement("img");
    const capEl = document.createElement("div");
    capEl.className = "lightbox-caption";

    overlay.append(closeBtn, imgEl, capEl);
    document.body.appendChild(overlay);

    const close = () => {
      overlay.classList.remove("open");
      document.body.style.overflow = "";
    };

    shots.forEach((shot) => {
      shot.addEventListener("click", () => {
        imgEl.src = shot.currentSrc || shot.src;
        imgEl.alt = shot.alt || "";
        const fig = shot.closest("figure");
        const capText = fig?.querySelector("figcaption span")?.textContent || shot.alt || "";
        capEl.textContent = capText;
        overlay.classList.add("open");
        document.body.style.overflow = "hidden";
      });
    });

    overlay.addEventListener("click", close);
    closeBtn.addEventListener("click", (e) => {
      e.stopPropagation();
      close();
    });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && overlay.classList.contains("open")) {
        close();
      }
    });
  }
})();
