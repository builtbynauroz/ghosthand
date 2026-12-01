export type Win = { app: string; title: string; x: number; y: number; w: number; h: number }

export type Note = { ts: number; k: string; d: string }

export type Act = { ts: number; a: string; d: string; app: string }

/** What the watcher writes to state.json each second. */
export type EyesState = {
  ts: number
  paused: string | null
  alarm: string | null
  screen: { w: number; h: number }
  front: Win | null
  work: Win | null
  cursor: { x: number; y: number }
  changedAt: number
  ocrAt: number
  userAt: number
  events: Note[]
  actions: Act[]
}

/** A 240-pixel-wide RGB thumbnail of the screen, base64. */
export type Thumb = { w: number; h: number; rgb: string }

declare module 'claude-code' {
  interface PluginState {
    eyes: { view: Shaped<EyesState | null> }
  }
}
