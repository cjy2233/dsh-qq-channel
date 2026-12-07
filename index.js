/**
 * dsh-qq-channel — the QQ ⇄ desktop bridge as one DSH plugin.
 *
 * What it gives the agent:
 *   - tools to send over QQ / mail and to inspect the channel
 *   - a per-session record of where the current turn came from (QQ or the desktop client)
 *   - a tool guard that refuses `ask_user_question` on QQ turns: a modal question blocks
 *     the composer, and while it is open the QQ watcher cannot paste new messages in
 *   - `desktop_state`, a one-call foreground/window report used before driving the screen
 *   - `dsh_window_show`, to bring the app back after it was hidden to the tray
 *
 * No @deepseek-ai imports: everything goes through `ctx`, so the plugin also loads from a
 * plain directory linked into a profile.
 */
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { readFile } from 'node:fs/promises'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const execFileAsync = promisify(execFile)
const here = dirname(fileURLToPath(import.meta.url))
const scripts = join(here, 'scripts')

const DEFAULTS = {
  botUin: '1684462808',
  masterUin: '2707205622',
  napcatConfig: 'D:\\Deepseek\\news\\qq-bridge\\napcat\\config\\onebot11_1684462808.json',
  onebotBase: 'http://127.0.0.1:3000',
  mailTo: ['cjy0072026@outlook.com', '2707205622@qq.com'],
  dshProcess: 'DeepSeek Harness',
}
const CONFIG_FILE = join(here, 'qq-channel.config.json')
const QQ_PREFIX = /(?:^|\n)\s*【QQ\s[^】]*发来】/

const textContent = value => [{ type: 'text', text: typeof value === 'string' ? value : JSON.stringify(value, null, 2) }]

async function settings() {
  try {
    const raw = await readFile(CONFIG_FILE, 'utf8')
    return { ...DEFAULTS, ...JSON.parse(raw) }
  } catch {
    return { ...DEFAULTS }
  }
}

async function powershell(args, { timeout = 60_000 } = {}) {
  const { stdout, stderr } = await execFileAsync(
    'powershell.exe',
    ['-NoProfile', '-ExecutionPolicy', 'Bypass', ...args],
    { timeout, windowsHide: true, maxBuffer: 16 * 1024 * 1024 },
  )
  return { stdout: stdout.trim(), stderr: stderr.trim() }
}

async function oneBot(config) {
  const result = { base: config.onebotBase, ok: false, login: null, status: null, error: null }
  try {
    const raw = await readFile(config.napcatConfig, 'utf8')
    const token = JSON.parse(raw).network.httpServers[0].token
    const headers = { Authorization: `Bearer ${token}` }
    const signal = () => AbortSignal.timeout(8000)
    result.login = await (await fetch(`${config.onebotBase}/get_login_info`, { method: 'POST', headers, signal: signal() })).json()
    result.status = await (await fetch(`${config.onebotBase}/get_status`, { method: 'POST', headers, signal: signal() })).json()
    result.ok = result.login?.status === 'ok'
  } catch (error) {
    result.error = String(error?.message ?? error)
  }
  return result
}

/** Text of one user message, tolerating the block/string shapes DSH has used. */
function messageText(message) {
  const content = message?.content
  if (typeof content === 'string') return content
  if (!Array.isArray(content)) return ''
  return content
    .filter(block => block && block.type === 'text' && typeof block.text === 'string')
    .map(block => block.text)
    .join('\n')
}

export const inject = ['tools']

export function apply(ctx) {
  const askedAt = new Map() // sessionId -> last time a structured question opened

  /** Latest user message of a live session, read from the session store (no event bookkeeping). */
  const lastUserText = id => {
    try {
      const sessions = ctx.get('sessions')
      const session = sessions?.get?.(id)
      if (!session) return ''
      const events = session.ownEvents()
      // The human message of THIS turn is the first user message after its turn/start;
      // later user messages in the same turn are runtime context, not the human's words.
      let from = 0
      for (let at = events.length - 1; at >= 0; at -= 1) {
        if (events[at]?.type === 'turn/start') { from = at; break }
      }
      for (let at = from; at < events.length; at += 1) {
        const event = events[at]
        if (event?.type === 'user/message') return messageText(event.data)
      }
    } catch {}
    return ''
  }
  ctx.effect(() => {
    const cleanups = []

    cleanups.push(
      ctx.tools.guard(exec => {
        const id = exec?.agent?.id
        if (exec?.name !== 'ask_user_question') return undefined
        if (!QQ_PREFIX.test(lastUserText(id))) return undefined
        askedAt.set(id, Date.now())
        return {
          reason:
            'Refused: this turn came from QQ. A modal question would hold the composer, ' +
            'and the QQ watcher would not be able to paste the next message in. ' +
            'Ask in the reply text instead — state the default you will take and what to reply to change it.',
          info: { name: 'ask_user_question', code: 'QQ_TURN_NO_MODAL' },
        }
      }),
    )

    cleanups.push(
      ctx.tools.register({
        name: 'qq_source',
        description: 'Report where the current turn came from (QQ bridge or desktop client), per session.',
        parameters: { type: 'object', properties: {}, additionalProperties: false },
        output: { schema: { type: 'object', additionalProperties: true }, render: (_args, value) => textContent(value) },
        async execute(_args, exec) {
          const id = exec?.agent?.id
          const text = lastUserText(id)
          return {
            session: id ?? null,
            source: text === '' ? 'unknown' : (QQ_PREFIX.test(text) ? 'qq' : 'desktop'),
            lastQuestionAt: askedAt.has(id) ? new Date(askedAt.get(id)).toISOString() : null,
            sample: text.slice(0, 60),
          }
        },
      }),
    )

    cleanups.push(
      ctx.tools.register({
        name: 'desktop_state',
        description:
          'One call before driving the screen: real foreground window (visibility, minimized, DWM-cloaked, area), ' +
          'every visible DSH window, and a verdict — safe / foreground-stolen / dsh-hidden / no-real-foreground. ' +
          'Use it when a click may have landed elsewhere, when another app stole the foreground, or after a dialog closed.',
        parameters: {
          type: 'object',
          properties: {
            expectTitle: { type: 'string', description: 'Optional window title substring the next action targets.' },
          },
          additionalProperties: false,
        },
        output: { schema: { type: 'object', additionalProperties: true }, render: (_args, value) => textContent(value) },
        async execute(args) {
          const config = await settings()
          const expect = String(args?.expectTitle ?? '').replace(/'/g, "''")
          const { stdout } = await powershell([
            '-File',
            join(scripts, 'foreground.ps1'),
            '-ProcessName',
            config.dshProcess,
            '-ExpectTitle',
            expect,
          ])
          try {
            return JSON.parse(stdout)
          } catch {
            return { raw: stdout }
          }
        },
      }),
    )
    cleanups.push(
      ctx.tools.register({
        name: 'dsh_window_show',
        description: 'Bring the DSH desktop window back on screen and to the front after it was hidden to the tray.',
        parameters: { type: 'object', properties: {}, additionalProperties: false },
        output: { schema: { type: 'string' }, render: (_args, value) => textContent(value) },
        async execute() {
          const { stdout } = await powershell(['-File', join(scripts, 'show-dsh.ps1')], { timeout: 120_000 })
          return 'show: ' + (stdout || 'done')
        },
      }),
    )

    cleanups.push(
      ctx.tools.register({
        name: 'qq_channel_status',
        description: 'Inspect the QQ ⇄ desktop channel: NapCat OneBot reachability, bot login, watcher process, last injection state.',
        parameters: { type: 'object', properties: {}, additionalProperties: false },
        output: { schema: { type: 'object', additionalProperties: true }, render: (_args, value) => textContent(value) },
        async execute() {
          const config = await settings()
          const onebot = await oneBot(config)
          const watcher = await powershell([
            '-Command',
            'Get-CimInstance Win32_Process -Filter "Name=\'powershell.exe\'" | ' +
              'Where-Object { $_.CommandLine -match \'qq-watch\\.ps1\' -and $_.CommandLine -notmatch \'CimInstance\' } | ' +
              'ForEach-Object { "{0}|{1}" -f $_.ProcessId, $_.CommandLine }',
          ]).catch(() => ({ stdout: '' }))
          let cursor = null
          try {
            cursor = JSON.parse(await readFile(join(here, 'scripts', 'qq-state.json'), 'utf8'))
          } catch {}
          return {
            bot: config.botUin,
            master: config.masterUin,
            onebot,
            watchers: watcher.stdout.split(/\r?\n/).filter(Boolean),
            cursor,
          }
        },
      }),
    )

    cleanups.push(
      ctx.tools.register({
        name: 'qq_send_text',
        description: 'Send a plain-text message to master over QQ through the bot account.',
        parameters: {
          type: 'object',
          properties: { text: { type: 'string', description: 'Message body.' } },
          required: ['text'],
          additionalProperties: false,
        },
        output: { schema: { type: 'string' }, render: (_args, value) => textContent(value) },
        async execute(args) {
          const body = String(args?.text ?? '')
          if (!body.trim()) throw new Error('text is required')
          const config = await settings()
          const escaped = body.replace(/'/g, "''")
          const { stdout } = await powershell(
            ['-File', join(scripts, 'qq-send.ps1'), '-Text', escaped, '-To', config.masterUin, '-TokenFile', config.napcatConfig],
            { timeout: 60_000 },
          )
          return stdout || 'sent'
        },
      }),
    )

    cleanups.push(
      ctx.tools.register({
        name: 'qq_notify',
        description: 'Notify master over QQ plus the configured mailboxes. Use for reports and alerts, not for chat.',
        parameters: {
          type: 'object',
          properties: { text: { type: 'string', description: 'Notification body.' } },
          required: ['text'],
          additionalProperties: false,
        },
        output: { schema: { type: 'string' }, render: (_args, value) => textContent(value) },
        async execute(args) {
          const body = String(args?.text ?? '')
          if (!body.trim()) throw new Error('text is required')
          const config = await settings()
          const escaped = body.replace(/'/g, "''")
          const { stdout } = await powershell(
            ['-File', join(scripts, 'notify.ps1'), '-Text', escaped, '-Mail', (config.mailTo ?? []).join(',')],
            { timeout: 300_000 },
          )
          return stdout || 'sent'
        },
      }),
    )

    return () => {
      for (const dispose of cleanups) {
        try {
          dispose()
        } catch {}
      }
      askedAt.clear()
    }
  })
}
