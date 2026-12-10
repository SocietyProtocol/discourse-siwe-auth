import type { Hex } from 'viem'

/**
 * Which address a wallet signs in to the forum as. The same rule as the
 * Outpost app's outpostIdentity (web3-app-client src/lib/outpost-routing.ts):
 *
 * - A wallet that is already a deployed contract (a Safe, such as the SP DAO
 *   and Security Council multisigs, or another smart wallet) signs in as
 *   itself, with its own ERC-1271 signature, as before smart accounts. Its
 *   badges are on that address, and a Safe cannot produce the EOA owner
 *   signature a Light Account expects.
 * - Everyone else (a plain EOA, or an EOA with an EIP-7702 delegation) signs
 *   in as their Light Account.
 */
const EIP7702_DELEGATION_PREFIX = '0xef0100'

export function signsInAsItself(code: Hex | null | undefined): boolean {
  if (!code || code === '0x') return false
  return !code.toLowerCase().startsWith(EIP7702_DELEGATION_PREFIX)
}
