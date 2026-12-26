(() => {
  "use strict";

  const i18nNode = document.getElementById("pro-i18n-data");
  const I18N = i18nNode ? JSON.parse(i18nNode.textContent) : { en: {}, zh: {} };

  function detectLang() {
    try {
      const saved = localStorage.getItem("velora_site_lang");
      if (saved === "en" || saved === "zh") return saved;
    } catch (_) {}
    return (navigator.language || "").toLowerCase().startsWith("zh") ? "zh" : "en";
  }

  let lang = detectLang();

  function t(key) {
    return (I18N[lang] && I18N[lang][key]) || (I18N.en && I18N.en[key]) || key;
  }

  function applyLang(next, persist) {
    lang = next === "zh" ? "zh" : "en";
    if (persist) {
      try {
        localStorage.setItem("velora_site_lang", lang);
      } catch (_) {}
    }
    document.documentElement.lang = lang === "zh" ? "zh-Hans" : "en";
    document.title = t("page_title");
    document.querySelectorAll("[data-i18n]").forEach((el) => {
      el.textContent = t(el.dataset.i18n);
    });
    document.querySelectorAll("[data-i18n-placeholder]").forEach((el) => {
      el.placeholder = t(el.dataset.i18nPlaceholder);
    });
    const enBtn = document.getElementById("lang-en");
    const zhBtn = document.getElementById("lang-zh");
    if (enBtn && zhBtn) {
      enBtn.classList.toggle("active", lang === "en");
      enBtn.setAttribute("aria-pressed", String(lang === "en"));
      zhBtn.classList.toggle("active", lang === "zh");
      zhBtn.setAttribute("aria-pressed", String(lang === "zh"));
    }
  }

  function renderVotes(stats) {
    if (!stats || !stats.votes) return;
    document.querySelectorAll("[data-vote-key]").forEach((el) => {
      const key = el.getAttribute("data-vote-key");
      if (key && typeof stats.votes[key] === "number") {
        el.textContent = String(stats.votes[key]);
      }
    });
  }

  async function loadStats() {
    try {
      const resp = await fetch("/api/waitlist/stats", { method: "GET" });
      if (!resp.ok) return;
      const data = await resp.json();
      if (data && data.ok) renderVotes(data);
    } catch (_) {}
  }

  function bindForm(formId, statusId, kind) {
    const form = document.getElementById(formId);
    const statusEl = document.getElementById(statusId);
    if (!form || !statusEl) return;

    form.addEventListener("submit", async (evt) => {
      evt.preventDefault();
      const submitBtn = form.querySelector('button[type="submit"]');
      const email = String((form.elements.email && form.elements.email.value) || "").trim();
      const note = String((form.elements.note && form.elements.note.value) || "").trim();
      const website = String((form.elements.website && form.elements.website.value) || "").trim();
      const teamSize = form.elements.team_size ? String(form.elements.team_size.value || "") : "";
      const interests = Array.from(form.querySelectorAll('input[name="interests"]:checked')).map(
        (cb) => cb.value
      );

      statusEl.className = "form-status";
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) {
        statusEl.textContent = t("msg_invalid_email");
        statusEl.classList.add("is-error");
        return;
      }
      if (kind === "pro" && interests.length === 0) {
        statusEl.textContent = t("msg_select_interest");
        statusEl.classList.add("is-error");
        return;
      }

      if (submitBtn) submitBtn.disabled = true;
      statusEl.textContent = t("msg_submitting");

      try {
        const resp = await fetch("/api/waitlist", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            kind,
            email,
            interests,
            team_size: teamSize,
            note,
            lang,
            website,
          }),
        });
        const data = await resp.json().catch(() => ({}));
        if (resp.ok && data.ok) {
          if (data.stats) renderVotes(data.stats);
          statusEl.textContent =
            kind === "enterprise"
              ? t("msg_ent_saved")
              : data.updated
                ? t("msg_updated")
                : t("msg_saved");
          statusEl.classList.add("is-ok");
        } else if (resp.status === 429) {
          statusEl.textContent = t("msg_rate_limited");
          statusEl.classList.add("is-error");
        } else if (data.error === "invalid_email") {
          statusEl.textContent = t("msg_invalid_email");
          statusEl.classList.add("is-error");
        } else if (data.error === "select_interest") {
          statusEl.textContent = t("msg_select_interest");
          statusEl.classList.add("is-error");
        } else {
          statusEl.textContent = t("msg_network_err");
          statusEl.classList.add("is-error");
        }
      } catch (_) {
        statusEl.textContent = t("msg_network_err");
        statusEl.classList.add("is-error");
      } finally {
        if (submitBtn) submitBtn.disabled = false;
      }
    });
  }

  const enBtn = document.getElementById("lang-en");
  const zhBtn = document.getElementById("lang-zh");
  if (enBtn) enBtn.addEventListener("click", () => applyLang("en", true));
  if (zhBtn) zhBtn.addEventListener("click", () => applyLang("zh", true));

  applyLang(lang, false);
  bindForm("pro-form", "pro-status", "pro");
  bindForm("ent-form", "ent-status", "enterprise");
  loadStats();
})();
