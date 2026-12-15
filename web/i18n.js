/* Rebord interface strings. English is the source language: every string in the code is the key.
   The translations live in the app bundle's native localization files (Resources/fr.lproj/Localizable.strings);
   the Mac app reads the table of the chosen language and hands it to this page (i18n.set). */
(() => {
  "use strict";
  let table = {}, code = "en";
  /** Translate an English string; %@ placeholders are filled in order. */
  window.t = (s, ...args) => {
    let r = (code !== "en" && table[s]) || s;
    args.forEach(v => { r = r.replace("%@", v); });
    return r;
  };
  function apply(root) {
    root.querySelectorAll("[data-i18n]").forEach(el => { el.textContent = t(el.dataset.i18n); });
    root.querySelectorAll("[data-i18n-title]").forEach(el => { el.title = t(el.dataset.i18nTitle); });
    root.querySelectorAll("[data-i18n-ph]").forEach(el => { el.placeholder = t(el.dataset.i18nPh); });
  }
  window.i18n = {
    set(strings, newCode) {
      table = strings || {};
      code = newCode === "fr" ? "fr" : "en";
      document.documentElement.lang = code;
      apply(document);
      window.dispatchEvent(new Event("langchange"));
    },
    get code() { return code; },
    apply
  };
})();
