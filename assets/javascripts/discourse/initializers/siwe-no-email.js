// Marks the page, so the stylesheet can hide what no Discourse setting hides.
export default {
  name: "siwe-no-email",

  initialize(owner) {
    if (owner.lookup("service:site-settings").siwe_no_email) {
      document.documentElement.classList.add("siwe-no-email");
    }
  },
};
