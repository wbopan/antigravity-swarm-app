// Builds Swarm/Web/bloub-data.js, the avatar tables Agentix draws from (Swift and the page alike).
// Source: github.com/jeremy-prt/bloub (MIT), pinned below. Run with bun:
//   git clone https://github.com/jeremy-prt/bloub ~/tmp/bloub && git -C ~/tmp/bloub checkout b4bb3c1
//   BLOUB=~/tmp/bloub bun ios/scripts/bloub_tables.ts
// Each entry is one resting frame of the engine (state idle, no blink) for a shape and a face:
// `b` the 64 outline points (x, y pairs, ball radius 100) drawn as a closed Catmull-Rom curve with
// tension 1/6, `e` the two eyes as [w, h, a, b, c, d, tx, ty]: a w by h capsule centred on the
// origin, placed by that affine matrix and cut out of the body. `g` is the same two eyes with the head
// turned to each point of the gaze grid (`gaze.yaw` by `gaze.pitch`, degrees, yaw outer), 16 numbers a
// point: bloub keeps its eyes on a sphere, so a turned head moves, narrows and tilts them; the app
// interpolates between grid points. The grid runs through bloub's resting gaze, whose point is `e`.
const root = process.env.BLOUB ?? `${process.env.HOME}/tmp/bloub`
const { BotEngine } = await import(`${root}/src/bot/engine.ts`)
const { SHAPES } = await import(`${root}/src/bot/skins.ts`)
const { EXPRESSION_BY_ID } = await import(`${root}/src/bot/expressions.ts`)
const { liveliness, REST_GAZE } = await import(`${root}/src/bot/face.ts`)

const T = 1.2 // after the opening morph, eyes open
if (liveliness(T).lid !== 1) throw new Error('T falls on a blink')
const FACES = ['neutre', 'attentif', 'heureux', 'curieux', 'fier', 'timide', 'excite', 'surpris', 'blase']
// 15 degree steps through the resting gaze (yaw 28.49 right, pitch 28.62 up)
const YAWS = [-5, -4, -3, -2, -1, 0, 1].map((k) => r2(REST_GAZE.yaw + 15 * k))
const PITCHES = [-4, -3, -2, -1, 0, 1].map((k) => r2(REST_GAZE.pitch + 15 * k))
const r1 = (v: number) => Math.round(v * 10) / 10
const r3 = (v: number) => Math.round(v * 1000) / 1000
function r2(v: number) { return Math.round(v * 100) / 100 }

const rest: Record<string, { b: number[]; e: number[][]; g: number[] }> = {}
const eyesOf = (f: any) => f.eyes.map((eye: any) => {
  const [x0, y0] = eye.d.match(/^M(-?[\d.]+) (-?[\d.]+)/).slice(1).map(Number)
  const r = Number(eye.d.match(/A(-?[\d.]+)/)[1])
  const m = eye.matrix.match(/matrix\(([^)]*)\)/)[1].split(',').map(Number)
  return [r1(-x0 * 2), r1((r - y0) * 2), ...m.slice(0, 4).map(r3), r1(m[4]), r1(m[5])]
})
for (const shape of SHAPES) {
  for (const face of FACES) {
    const eng = new BotEngine(100, 'idle', shape.radii, EXPRESSION_BY_ID.get(face))
    const look = (yaw: number, pitch: number) => {
      eng.setLook({ yaw, pitch, mix: 1, spin: 0, wander: 0 }, 0, 0.001)
      const f = eng.sample(T)
      const e = eyesOf(f)
      if (e.length !== 2) throw new Error(`${shape.id}/${face} at ${yaw},${pitch}: ${e.length} eyes`)
      return { f, e }
    }
    const { f, e } = look(REST_GAZE.yaw, REST_GAZE.pitch)
    const pts = (eng as any).pts as { x: number; y: number }[]
    const b = pts.flatMap((p) => [r1(p.x), r1(p.y)])
    const g: number[] = []
    for (const yaw of YAWS) for (const pitch of PITCHES) g.push(...look(yaw, pitch).e.flat())
    rest[`${shape.id}/${face}`] = { b, e, g }
  }
}
// One script the page loads before bloub.js; Bloub.swift reads the JSON object out of it.
const out = new URL('../Swarm/Web/bloub-data.js', import.meta.url).pathname
await Bun.write(out, `window.BLOUB_DATA = ${JSON.stringify({ shapes: SHAPES.map((s: any) => s.id), faces: FACES, gaze: { yaw: YAWS, pitch: PITCHES }, rest })};\n`)
console.log(out, Object.keys(rest).length)
