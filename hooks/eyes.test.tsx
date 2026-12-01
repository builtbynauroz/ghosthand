import { expect, test } from 'claude-code/testing'

import { cellsFor } from './register'

const PANE = {
  plugin: 'eyes',
  component: 'Pane',
  requestId: 'eyes',
  props: {
    title: 'Screen',
    isFocused: false,
    bodyColumns: 40,
    placement: 'dock',
    scroll: { offset: 0, bodyRows: 20 },
    view: {},
  },
} as const

function words(cells: string): number[] {
  const binary = atob(cells)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
  return Array.from(new Uint32Array(bytes.buffer))
}

test('a cell holds four pixels: the quadrant glyph draws the brighter ones, the background the rest', async () => {
  // 2 x 2 pixels: red, green / blue, white. Green and white are brighter than the mean,
  // so the right half block draws their average over the average of red and blue.
  const rgb = btoa(String.fromCharCode(255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255))
  const cells = words(cellsFor({ w: 2, h: 2, rgb }, 1, 1))

  expect(cells).toEqual([0x2590, 0x80ff80, 0x800080])
})

test('a cell of one color is a full block', async () => {
  const rgb = btoa(String.fromCharCode(10, 20, 30, 10, 20, 30, 10, 20, 30, 10, 20, 30))

  expect(words(cellsFor({ w: 2, h: 2, rgb }, 1, 1))).toEqual([0x2588, 0x0a141e, 0x0a141e])
})

test('with no picture yet the cells are blank in the terminal colors', async () => {
  expect(words(cellsFor(null, 1, 1))).toEqual([0x20, 0x01000000, 0x01000000])
})

test('the panel says when eyes is not watching, on every surface', async ($, on) => {
  on('ui.open', () => ({ value: { isPlaced: true } }))

  for (const surface of ['terminal', 'desktop', 'vscode', 'mobile'] as const) {
    const ui = await $.ui.mount({ ...PANE, surface })

    expect((await ui.find({ type: 'Text', text: /not watching/ }))?.text).toBe('eyes: not watching (/eyes on)')
    await ui.unmount()
  }
})
