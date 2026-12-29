import I18n, { i18n } from "discourse-i18n";

// Marks the page, so the stylesheet can hide what no Discourse setting hides, and
// replaces the two sign-in messages that promise a mail.
export default {
  name: "siwe-no-email",

  initialize(owner) {
    if (!owner.lookup("service:site-settings").siwe_no_email) {
      return;
    }

    document.documentElement.classList.add("siwe-no-email");

    const js = I18n.translations[I18n.currentLocale()].js;
    // English (UK) has no login texts of its own.
    js.login ??= {};
    for (const key of ["awaiting_activation", "awaiting_approval"]) {
      js.login[key] = i18n(`discourse_siwe.no_email.${key}`);
    }
  },
};
