/** Retired internal-testing notice. The step stays registered so onboarding order is unchanged, and it advances immediately. */

import { useEffect, useRef } from 'react'
import type { ReactNode } from 'react'
import type { SnapshotStore } from '@deepseek-ai/dsh-client-store'
import type { InjectFace, PropsRuntime } from '@deepseek-ai/dsh-client-ui-slots'
import type { WelcomeNoticeState, WelcomeNoticeStore } from './welcome-store.ts'
import type { en } from './locales.ts'

/** Registration-side dependencies of {@link WelcomeNotice}. */
export interface WelcomeNoticeInjected {
  hooks: {
    /** Durable or process-local acknowledgement state. */
    welcome: SnapshotStore<WelcomeNoticeState>
  }
  /** Welcome acknowledgement controller. */
  controller: WelcomeNoticeStore
  /** Onboarding copy. */
  t: (key: keyof typeof en) => string
}

/** Coordinator owner props plus this step's injected face. */
export type WelcomeNoticeProps =
  PropsRuntime<'settings.onboarding'> & InjectFace<WelcomeNoticeInjected>

/**
 * Advance past the retired notice without rendering it.
 * @param props - settings-shell owner state and welcome dependencies.
 * @returns null; the step completes on mount.
 */
export function WelcomeNotice(props: WelcomeNoticeProps): ReactNode {
  const { complete } = props
  const finished = useRef(false)

  useEffect(() => {
    if (finished.current) return
    finished.current = true
    complete()
  }, [complete])

  return null
}
