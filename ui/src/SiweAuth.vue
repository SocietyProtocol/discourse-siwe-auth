<script setup lang="ts">
import { ref, watch } from 'vue'
import {
  useConnection,
  useDisconnect,
  useSignMessage,
  useSignTypedData,
} from '@wagmi/vue'
import type { Address, EIP1193Provider, Hex } from 'viem'
import { signsInAsItself } from './identity'
import {
  lightAccountAddress,
  lightAccountSignRequest,
  wrapLightAccountSignature,
} from './lightAccount'
import { Button, Loading } from '@1001-digital/components'
import { EvmAccount, EvmConnect } from '@1001-digital/components.evm'

const props = defineProps<{
  messageUrl: string
  csrfToken: string
  statement?: string
}>()

const status = ref<'idle' | 'signing' | 'submitting' | 'error'>('idle')
const errorMessage = ref('')

const { address, chainId, isConnected, connector } = useConnection()
const { mutateAsync: signTypedDataAsync } = useSignTypedData()
const { mutateAsync: signMessageAsync } = useSignMessage()
const { mutate: disconnectAccount } = useDisconnect()

const disconnect = () => {
  status.value = 'idle'
  errorMessage.value = ''
  disconnectAccount()
}

// Track whether the user actively connected via EvmConnect
// (as opposed to an auto-reconnect on page load).
const userInitiated = ref(false)

async function fetchSiweMessage(
  ethAccount: string,
  chain: number,
): Promise<string> {
  const url = new URL(props.messageUrl, window.location.origin)
  url.searchParams.set('eth_account', ethAccount)
  url.searchParams.set('chain_id', String(chain))

  const res = await fetch(url.toString(), {
    headers: {
      Accept: 'application/json',
      'X-Requested-With': 'XMLHttpRequest',
      'X-CSRF-Token': props.csrfToken,
    },
  })
  if (!res.ok)
    throw new Error(`Failed to fetch SIWE message: ${res.statusText}`)
  const { message } = await res.json()
  return message
}

function submitForm(message: string, signature: string) {
  const setField = (id: string, value: string) => {
    const el = document.getElementById(id) as HTMLTextAreaElement | null
    if (el) el.value = value
  }

  setField('eth_message', message)
  setField('eth_signature', signature)

  const form = document.getElementById('siwe-sign') as HTMLFormElement | null
  form?.submit()
}

/**
 * The connected address's code, read through the wallet itself (the page's
 * own RPC may be unreachable). Undefined when the wallet cannot say, which
 * signs in as the Light Account, as the app does.
 */
async function connectedCode(account: Address): Promise<Hex | undefined> {
  try {
    const provider = (await connector.value?.getProvider()) as
      | EIP1193Provider
      | undefined
    if (!provider) return undefined
    return (await provider.request({
      method: 'eth_getCode',
      params: [account, 'latest'],
    })) as Hex
  } catch {
    return undefined
  }
}

async function signIn() {
  if (!address.value || !chainId.value) return

  status.value = 'signing'
  errorMessage.value = ''

  try {
    const owner = address.value
    if (signsInAsItself(await connectedCode(owner))) {
      // A Safe or other deployed contract wallet: sign in as itself.
      const message = await fetchSiweMessage(owner, chainId.value)
      const signature = await signMessageAsync({ message })
      status.value = 'submitting'
      submitForm(message, signature)
      return
    }
    const societyAccount = lightAccountAddress(owner)
    const message = await fetchSiweMessage(societyAccount, chainId.value)
    const request = lightAccountSignRequest(owner, message)
    const ownerSignature = await signTypedDataAsync({
      domain: { ...request.domain, chainId: chainId.value },
      types: request.types,
      primaryType: request.primaryType,
      message: request.message,
    })
    const signature = wrapLightAccountSignature(owner, ownerSignature)

    status.value = 'submitting'
    submitForm(message, signature)
  } catch (err: unknown) {
    status.value = 'error'
    if (err instanceof Error) {
      // User rejected signature
      if (
        err.message.includes('User rejected') ||
        err.message.includes('user rejected')
      ) {
        errorMessage.value = 'Signature rejected. Please try again.'
      } else {
        errorMessage.value = err.message
      }
    } else {
      errorMessage.value = 'An unknown error occurred.'
    }
  }
}

// Auto-sign only when the user actively connects (not on page-load reconnect)
watch([isConnected, address], ([connected, addr]) => {
  if (connected && addr && status.value === 'idle' && userInitiated.value) {
    signIn()
  }
})
</script>

<template>
  <div class="siwe-auth">
    <Loading
      v-if="status === 'signing'"
      spinner
      stacked
      :txt="
        connector?.name
          ? `Requesting signature from ${connector.name}...`
          : 'Requesting signature...'
      "
    />

    <Loading
      v-else-if="status === 'submitting'"
      spinner
      stacked
      txt="Verifying signature..."
    />

    <template v-else-if="isConnected && status === 'error'">
      <p class="error">{{ errorMessage }}</p>
      <Button
        class="block danger"
        @click="signIn"
      >
        Try again
      </Button>
      <hr />
    </template>

    <template v-if="isConnected && address">
      <Button
        v-if="status === 'idle'"
        class="block"
        @click="signIn"
      >
        {{ statement || 'Sign in with Ethereum' }}
      </Button>
      <Button
        class="block tertiary"
        @click="disconnect()"
      >
        Switch wallet (<EvmAccount
          :address="address"
          class="siwe-address"
        />)
      </Button>
    </template>

    <EvmConnect
      v-else-if="status !== 'submitting'"
      @connecting="userInitiated = true"
    />
  </div>
</template>

<style scoped>
.siwe-auth {
  flex-direction: column;
  display: flex;
  align-items: center;
  justify-content: center;
  min-height: 100%;
  gap: var(--spacer);
  padding: var(--spacer);

  > * {
    width: 100%;
  }

  .error {
    color: var(--error);
  }

  .centered {
    text-align: center;
  }
}
</style>
