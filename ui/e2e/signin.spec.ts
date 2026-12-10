import { test as base, expect, type Page } from '@playwright/test'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { startDiscourseStub, type DiscourseStub } from './discourse-stub'
import { generatePrivateKey, privateKeyToAccount } from 'viem/accounts'
import { installWallet, GENERIC, METAMASK, type WalletInfo } from './wallet'
import {
  lightAccountAddress,
  lightAccountSignRequest,
  wrapLightAccountSignature,
} from '../src/lightAccount'
import { signsInAsItself } from '../src/identity'
import {
  SIWE_BUNDLE_URL,
  SIWE_BUNDLE_VERSION,
} from '../../assets/javascripts/discourse/lib/siwe-bundle-version.js'
import { BUNDLE_FILE, bundleVersion } from '../scripts/bundle-version.mjs'

/**
 * Loads the built bundle (public/javascripts/siwe.iife.js, or SIWE_BUNDLE)
 * the way the forum does (from the versioned URL the controller uses), in
 * Chromium, and clicks through the sign-in.
 * Nothing leaves 127.0.0.1: every other request and WebSocket is refused
 * and recorded.
 */
const BUNDLE = resolve(process.env.SIWE_BUNDLE ?? BUNDLE_FILE)

type Fixtures = {
  stub: DiscourseStub
  /** Console errors and page errors. */
  errors: string[]
  /** Hosts outside the stub the page tried to reach (refused). */
  outside: string[]
  /**
   * mountSiwe calls and shadow roots attached to #siwe-mount, one entry per
   * page load, and uncaught page errors. After every test it fails when a
   * page mounted the wallet UI more than once or threw (on the forum a
   * second mount threw "Shadow root cannot be created on a host which
   * already hosts a shadow tree").
   */
  mounts: { loads: MountCount[]; pageErrors: string[] }
}

type MountCount = { mountSiwe: number; shadowRoots: number }

const test = base.extend<Fixtures>({
  stub: async ({}, use) => {
    const stub = await startDiscourseStub(BUNDLE)
    await use(stub)
    await stub.close()
  },
  errors: async ({ page }, use) => {
    const errors: string[] = []
    page.on('console', (m) => m.type() === 'error' && errors.push(m.text()))
    page.on('pageerror', (e) => errors.push(e.message))
    await use(errors)
  },
  mounts: [
    async ({ page }, use) => {
      const mounts = { loads: [] as MountCount[], pageErrors: [] as string[] }
      page.on('pageerror', (e) => mounts.pageErrors.push(e.stack ?? e.message))
      await page.exposeFunction('__siweProbe', (kind: string) => {
        if (kind === 'load') mounts.loads.push({ mountSiwe: 0, shadowRoots: 0 })
        else mounts.loads[mounts.loads.length - 1][kind as keyof MountCount]++
      })
      await page.addInitScript(() => {
        const probe = (window as unknown as { __siweProbe: (k: string) => void })
          .__siweProbe
        void probe('load')
        const attach = Element.prototype.attachShadow
        Element.prototype.attachShadow = function (init) {
          if (this.id === 'siwe-mount') void probe('shadowRoots')
          return attach.call(this, init)
        }
        // The bundle assigns window.mountSiwe; count the calls to it.
        let mount: unknown
        Object.defineProperty(window, 'mountSiwe', {
          configurable: true,
          get: () => mount,
          set: (fn: (...a: unknown[]) => unknown) => {
            mount = function (this: unknown, ...a: unknown[]) {
              void probe('mountSiwe')
              return fn.apply(this, a)
            }
          },
        })
      })
      await use(mounts)
      expect(mounts.pageErrors, 'uncaught errors on the page').toEqual([])
      for (const load of mounts.loads) {
        expect(load.mountSiwe, 'mountSiwe calls on one page').toBeLessThanOrEqual(1)
        expect(load.shadowRoots, 'shadow roots on #siwe-mount').toBeLessThanOrEqual(1)
      }
    },
    { auto: true },
  ],
  outside: async ({ context, stub }, use) => {
    const outside: string[] = []
    const local = new URL(stub.origin).host
    await context.route('**/*', (route) => {
      const url = new URL(route.request().url())
      if (url.host === local || url.protocol === 'data:')
        return route.continue()
      outside.push(url.host)
      return route.abort('blockedbyclient')
    })
    await context.routeWebSocket(/.*/, (ws) => {
      outside.push(new URL(ws.url()).host)
      ws.close()
    })
    await use(outside)
  },
})

/** A wallet button in the connect list, by the name it shows. */
const walletButton = (mount: ReturnType<Page['locator']>, name: string) =>
  mount
    .locator('button.choose-connector')
    .filter({ hasText: new RegExp(`^\\s*${name}\\s*$`) })

const unresolved = (errors: string[]) =>
  errors.filter((e) => /Could not resolve/.test(e))

async function openAuth(
  page: Page,
  stub: DiscourseStub,
  opts: { walletConnect?: boolean } = {},
) {
  await page.goto(
    `${stub.origin}/discourse-siwe/auth${opts.walletConnect ? '?wc=1' : ''}`,
  )
  await page.waitForFunction(
    () => (window as unknown as { __siweMounted?: boolean }).__siweMounted,
  )
  // Loaded from the URL the controller uses, with the version query string.
  expect(stub.bundleRequests).toEqual([SIWE_BUNDLE_URL])
  return page.locator('#siwe-mount')
}

for (const [label, info] of [
  ['MetaMask (EIP-6963 io.metamask)', METAMASK],
  ['a generic injected wallet', GENERIC],
] as [string, WalletInfo][]) {
  for (const walletConnect of [false, true]) {
    test(`signs in with ${label}${walletConnect ? ', WalletConnect configured' : ''}`, async ({
      page,
      stub,
      errors,
      outside,
    }) => {
      const wallet = await installWallet(page, info)
      const mount = await openAuth(page, stub, { walletConnect })

      await walletButton(mount, info.name).click()

      // Either the form posts to the callback or the connect list shows its
      // error; check the console first so a failure names the cause.
      await expect(
        page
          .locator('#callback-result')
          .or(mount.getByText(/Failed to connect/)),
      ).toBeVisible()
      expect(unresolved(errors)).toEqual([])
      await expect(page.locator('#callback-result')).toHaveText('signed in')
      expect(wallet.calls.map((c) => c.method)).toEqual(
        expect.arrayContaining(['eth_requestAccounts', 'eth_signTypedData_v4']),
      )
      expect(stub.callbacks).toHaveLength(1)
      expect(stub.callbacks[0].failure).toBeNull()
      expect(stub.callbacks[0].owner).toBe(wallet.address)
      // Anything outside was refused; record it so a new dependency shows up.
      test
        .info()
        .annotations.push({
          type: 'refused hosts',
          description: [...new Set(outside)].join(', ') || 'none',
        })
    })
  }
}

// The SP DAO and Security Council badges are held by Safes. A Safe cannot
// make the EOA owner signature a Light Account needs, so a deployed
// contract wallet signs in as itself, as it did before smart accounts (the
// plugin checks it with ERC-1271).
test('a Safe signs in as itself, not as a Light Account', async ({
  page,
  stub,
}) => {
  const ownerKey = generatePrivateKey()
  const safe = '0x5afe5afe5afe5afe5afe5afe5afe5afe5afe5afe' as const
  stub.contractWallets.set(safe, privateKeyToAccount(ownerKey).address)
  const wallet = await installWallet(page, GENERIC, ownerKey, {
    contract: safe,
    code: '0x608060405273ffffffffffffffffffffffffffffffffffffffff600054167fa619486e',
  })
  const mount = await openAuth(page, stub)

  await walletButton(mount, GENERIC.name).click()

  await expect(page.locator('#callback-result')).toHaveText('signed in')
  const methods = wallet.calls.map((c) => c.method)
  expect(methods).toContain('personal_sign')
  expect(methods).not.toContain('eth_signTypedData_v4')
  expect(stub.callbacks).toHaveLength(1)
  expect(stub.callbacks[0].message.split('\n')[1].toLowerCase()).toBe(safe)
  expect(stub.callbacks[0].owner).toBeUndefined()
})

test('an EOA with an EIP-7702 delegation still signs in as its Light Account', async ({
  page,
  stub,
}) => {
  const wallet = await installWallet(page, GENERIC, generatePrivateKey(), {
    code: '0xef010063c0c19a282a1b52b07dd5a65b58948a07dae32b',
  })
  const mount = await openAuth(page, stub)

  await walletButton(mount, GENERIC.name).click()

  await expect(page.locator('#callback-result')).toHaveText('signed in')
  expect(wallet.calls.map((c) => c.method)).toContain('eth_signTypedData_v4')
  expect(stub.callbacks[0].message.split('\n')[1]).toBe(
    lightAccountAddress(wallet.address),
  )
  expect(stub.callbacks[0].owner).toBe(wallet.address)
})

test('only deployed, non-delegated code signs in as itself', () => {
  expect(signsInAsItself(undefined)).toBe(false)
  expect(signsInAsItself(null)).toBe(false)
  expect(signsInAsItself('0x')).toBe(false)
  expect(signsInAsItself('0xEF0100aabbccddeeff00112233445566778899aabbcc')).toBe(false)
  expect(signsInAsItself('0x6080604052')).toBe(true)
})

// On the forum a second instance of the controller mounted the bundle again
// on the same #siwe-mount, which threw. Also shows the mounts probe counts.
test('mounts the wallet UI once, without page errors', async ({
  page,
  stub,
  mounts,
}) => {
  await installWallet(page, GENERIC)
  const mount = await openAuth(page, stub, { walletConnect: true })
  await expect(walletButton(mount, GENERIC.name)).toBeVisible()
  await page.waitForTimeout(500)
  expect(mounts.loads).toEqual([{ mountSiwe: 1, shadowRoots: 1 }])
  expect(mounts.pageErrors).toEqual([])
})

test('lists MetaMask, WalletConnect and Safe once each', async ({
  page,
  stub,
}) => {
  await installWallet(page, METAMASK)
  const mount = await openAuth(page, stub, { walletConnect: true })
  const names = await mount.locator('button.choose-connector').allInnerTexts()
  expect(names.map((n) => n.trim().toLowerCase())).toEqual([
    'metamask',
    'walletconnect',
    'safe',
  ])
})

for (const button of ['WalletConnect', 'Safe']) {
  test(`the ${button} button starts WalletConnect without a missing-package error`, async ({
    page,
    stub,
    errors,
    outside,
  }) => {
    const mount = await openAuth(page, stub, { walletConnect: true })
    await walletButton(mount, button).click()

    // The WalletConnect SDK loads and tries to reach its relay or API (which
    // the test refuses). A missing SDK fails before any of that.
    await expect
      .poll(
        () =>
          unresolved(errors)[0] ??
          (outside.some((h) => /walletconnect|reown/.test(h))
            ? 'reached for the WalletConnect relay'
            : 'waiting'),
        { timeout: 20_000 },
      )
      .toBe('reached for the WalletConnect relay')
  })
}

// The bundle is served as immutable, so the controller loads it as
// siwe.iife.js?v=<content hash>; a stale hash would keep the old bundle in
// browsers and the CDN for a year.
test('the controller loads the bundle by its content hash', async () => {
  expect(SIWE_BUNDLE_URL).toBe(
    `/plugins/discourse-siwe-auth/javascripts/siwe.iife.js?v=${SIWE_BUNDLE_VERSION}`,
  )
  test.skip(
    BUNDLE !== BUNDLE_FILE,
    'SIWE_BUNDLE is not the committed bundle, so the committed hash is not for it',
  )
  expect(SIWE_BUNDLE_VERSION).toBe(bundleVersion(readFileSync(BUNDLE)))
})

// Guards the stand-in itself: a callback it accepts must be one the plugin
// would accept, so it has to turn down a signature from the wrong key.
test('the stand-in rejects a signature from a key that does not own the account', async ({
  stub,
}) => {
  const owner = privateKeyToAccount(generatePrivateKey())
  const other = privateKeyToAccount(generatePrivateKey())
  const account = lightAccountAddress(owner.address)
  const res = await fetch(
    `${stub.origin}/discourse-siwe/message?eth_account=${account}&chain_id=1`,
  )
  const { message } = (await res.json()) as { message: string }
  const req = lightAccountSignRequest(owner.address, message)
  const forged = await other.signTypedData({
    ...req,
    domain: { ...req.domain, chainId: 1 },
  })
  await fetch(`${stub.origin}/auth/siwe/callback`, {
    method: 'POST',
    body: new URLSearchParams({
      eth_message: message,
      eth_signature: wrapLightAccountSignature(owner.address, forged),
    }),
  })
  expect(stub.callbacks).toHaveLength(1)
  expect(stub.callbacks[0].failure).toMatch(/wrong signer/)
})
