// Server half of mcp-e2e.sh: drives the real cecilias-notes-mcp build
// while MCPServerRoundTripTests plays the app.
import { createRequire } from 'node:module'
import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const repo = process.env.MCP_REPO, root = '/tmp/cn-mcp-e2e', box = join(root, 'container')
const require = createRequire(join(repo, 'package.json'))
const load = p => import(pathToFileURL(require.resolve(p)).href)
const { Client } = await load('@modelcontextprotocol/sdk/client/index.js')
const { StdioClientTransport } = await load('@modelcontextprotocol/sdk/client/stdio.js')

let failed = 0
const check = (ok, msg) => { console.log(`${ok ? '✓' : '✗'} ${msg}`); if (!ok) failed++ }
const signal = (n, v = 'ok') => writeFileSync(join(root, n), v)
const wait = async n => {
  for (let i = 0; i < 900; i++) {
    if (existsSync(join(root, n))) return
    await new Promise(r => setTimeout(r, 200))
  }
  throw new Error(`app side never wrote ${n}`)
}
const client = new Client({ name: 'mcp-e2e', version: '0' }, { capabilities: {} })
await client.connect(new StdioClientTransport({
  command: process.execPath, args: [join(repo, 'dist', 'index.js')], stderr: 'ignore',
  env: { ...process.env, CECILIAS_NOTES_CONTAINER: box, CECILIAS_NOTES_DISABLE_MULTIPEER: '1' }
}))
const call = async (name, args) => {
  const r = await client.callTool({ name, arguments: args })
  if (r.isError) throw new Error(r.content[0].text)
  return JSON.parse(r.content[0].text)
}
const blocks = [
  { type: 'heading', content: 'Plan', level: 1 },
  { type: 'paragraph', content: 'First **bold** line — naïve café ✓' },
  { type: 'list', style: 'bullet', items: ['alpha', 'beta'] },
  { type: 'list', style: 'numbered', items: ['one', 'two'] },
  { type: 'code', content: 'let x = 1', language: 'swift' },
  { type: 'divider' },
  { type: 'quote', content: 'Stay curious', attribution: 'C.' },
  { type: 'callout', content: 'Mind the gap', kind: 'warning' }
]
const plain = b => { const { id, ...rest } = b; return JSON.stringify(rest, Object.keys(rest).sort()) }
try {
  const { notebook_id: id } = await call('create_notebook', {
    title: 'Server notebook', subject: 'MCP e2e', pages: [blocks, [{ type: 'paragraph', content: 'page two' }]] })
  signal('1-created', id)
  await wait('2-mirrored')
  const seen = await call('read_notebook', { notebook_id: id })
  check(seen.title === 'Renamed by hand', 'server sees a rename made in the app')
  check(seen.pages.length === 2, 'server sees both pages')
  const got = seen.pages[0].blocks.map(plain), want = blocks.map(plain)
  want.forEach((w, i) => check(got.includes(w), `block survives the round trip: ${blocks[i].type}`))
  if (want.some(w => !got.includes(w))) console.log('   app returned:', got.join('\n                 '))
  await call('append_to_notebook', { notebook_id: id, pages: [[{ type: 'paragraph', content: 'page three' }]] })
  signal('3-appended')
  await wait('4-mirrored')
  const last = await call('read_notebook', { notebook_id: id })
  check(last.pages.length === 3 && last.title === 'Renamed by hand', 'after the append: three pages, rename kept')
  const { notebooks } = await call('list_notebooks', {})
  check(notebooks.length === 1 && notebooks[0].pending_sync === false, 'nothing left pending')
  signal('5-done')
} catch (e) { check(false, String(e)) }
await client.close().catch(() => {})
process.exit(failed ? 1 : 0)
