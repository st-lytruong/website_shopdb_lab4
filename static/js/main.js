// ── Toast helper ──────────────────────────────────────────────────────────────
function showToast(msg, duration = 3000) {
  let el = document.getElementById("toast");
  if (!el) {
    el = document.createElement("div");
    el.id = "toast";
    document.body.appendChild(el);
  }
  el.textContent = msg;
  el.classList.add("show");
  setTimeout(() => el.classList.remove("show"), duration);
}

// ── Flush cache ───────────────────────────────────────────────────────────────
function flushCache() {
  const btn = document.querySelector(".btn-flush");
  if (btn) { btn.disabled = true; btn.textContent = "Flushing…"; }

  fetch("/cache/flush", { method: "POST" })
    .then(r => r.json())
    .then(data => {
      showToast(`✅ Cache flushed — ${data.keys_deleted} key(s) removed. Reloading…`);
      setTimeout(() => location.reload(), 1200);
    })
    .catch(() => {
      showToast("❌ Flush failed — check server logs");
      if (btn) { btn.disabled = false; btn.textContent = "🗑 Flush Cache"; }
    });
}

// ── Animate table rows on page load ──────────────────────────────────────────
document.addEventListener("DOMContentLoaded", () => {
  const rows = document.querySelectorAll("tbody tr");
  rows.forEach((row, i) => {
    row.style.opacity = "0";
    row.style.transform = "translateY(6px)";
    row.style.transition = `opacity 0.25s ease ${i * 12}ms, transform 0.25s ease ${i * 12}ms`;
    requestAnimationFrame(() => {
      row.style.opacity = "1";
      row.style.transform = "translateY(0)";
    });
  });
});
