import { test, expect } from '@playwright/test'
import { readFileSync } from 'node:fs'

/**
 * Runs the initializer for forums without email with stand-ins for the parts
 * of Discourse it uses. An error in an initializer leaves the forum blank.
 */
const INITIALIZER = readFileSync(
  new URL(
    '../../assets/javascripts/discourse/initializers/siwe-no-email.js',
    import.meta.url,
  ),
  'utf8',
)
const I18N = `
  export default {
    translations: JSON.parse(document.getElementById('texts').textContent),
    currentLocale: () => document.documentElement.lang,
  }
  export const i18n = (key) => 'new ' + key.split('.').pop()`

for (const [language, texts] of Object.entries({
  en: { js: { login: { title: 'Log in', awaiting_approval: 'old' } } },
  // Discourse has no login texts of its own in this language.
  en_GB: { js: {} },
})) {
  test(`the sign-in messages are replaced in ${language}`, async ({ page }) => {
    await page.route('http://forum.test/**', (route) => {
      const { pathname } = new URL(route.request().url())
      if (pathname === '/')
        return route.fulfill({
          contentType: 'text/html',
          body: `<html lang="${language}">
            <script type="importmap">{"imports":{"discourse-i18n":"/i18n.js"}}</script>
            <script type="application/json" id="texts">${JSON.stringify({ [language]: texts })}</script>`,
        })
      return route.fulfill({
        contentType: 'text/javascript',
        body: pathname === '/i18n.js' ? I18N : INITIALIZER,
      })
    })
    await page.goto('http://forum.test/')
    const login = await page.evaluate(`(async () => {
      const { default: initializer } = await import('/initializer.js')
      initializer.initialize({ lookup: () => ({ siwe_no_email: true }) })
      const { default: I18n } = await import('/i18n.js')
      return I18n.translations['${language}'].js.login
    })()`)
    expect(login).toEqual({
      ...(texts.js as { login?: object }).login,
      awaiting_activation: 'new awaiting_activation',
      awaiting_approval: 'new awaiting_approval',
    })
  })
}
