import CryptoKit
import Foundation

/// The program that keeps an agent running on a device while no Walrus is connected.
///
/// `attach` is what `ssh` runs. It passes lines between its stdio and a Unix socket, starting
/// `serve` first if nothing answers there. `serve` detaches from the SSH session, owns the
/// agent process, and numbers every line, so a `RemoteLink` that comes back gets exactly what
/// it missed and nothing twice.
///
/// A link is one client. The same client resumes. Another one (Walrus was quit, or it is another
/// Mac) adopts the agent only while a turn or a permission prompt is open: the relay answers
/// its `initialize` and `session/load` itself, since the agent is mid-turn, and then sends the
/// turn so far. An idle agent is ended instead, and a new one loads the conversation from disk
/// as it would here. So there is one way to restore history, not two.
enum RemoteRelay {
  /// Names the file on the device, so an update never rewrites one that is running.
  static let fileName = "relay-" + SHA256.hash(data: Data(source.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined() + ".js"

  static let source = #"""
    'use strict'
    const net = require('net'), fs = require('fs'), path = require('path'), os = require('os'), cp = require('child_process')
    const [, file, role, slot, agent, cwd, ...command] = process.argv
    const run = path.join(os.homedir(), '.walrus', 'run')
    fs.mkdirSync(run, { recursive: true, mode: 0o700 })
    fs.chmodSync(run, 0o700)  // only ours: anyone who can open a socket in it can use the agent
    // Socket paths have a small limit that a long home folder can pass; a relative one doesn't.
    process.chdir(run)
    // Each relay of a conversation is a generation, and its files are its own: `<slot>.<n>.lock`
    // holds its process id and, for `RemoteGit`, the real folder its agent works in. A dead one is replaced by creating the next number, which exactly
    // one process can do, and never by removing a file someone else may just have made.
    const name = (n, kind) => slot + '.' + n + '.' + kind
    const generations = kind => fs.readdirSync('.').filter(f => f.startsWith(slot + '.') && f.endsWith('.' + kind))
      .map(f => Number(f.slice(slot.length + 1, -kind.length - 1))).filter(Number.isInteger).sort((a, b) => b - a)
    const log = slot + '.log'
    // Of output nobody has read. Past it a client starts over instead of reading it all.
    const limit = 64e6
    const size = s => Buffer.byteLength(s)

    function lines(stream, onLine) {
      let parts = []
      stream.on('data', d => {
        let from = 0, at
        while ((at = d.indexOf(10, from)) >= 0) {
          parts.push(d.subarray(from, at)); from = at + 1
          const line = Buffer.concat(parts).toString('utf8'); parts = []
          if (line) onLine(line)
        }
        if (from < d.length) parts.push(d.subarray(from))
      })
    }
    const parse = s => { try { return JSON.parse(s) } catch { return null } }
    const control = o => JSON.stringify(o) + '\n'

    function attach() {
      const waiting = []
      let hello, server, closed = false
      const bye = () => { closed = true; if (server) server.end(); setTimeout(() => process.exit(0), 1000) }
      process.stdin.on('end', bye)
      process.stdin.on('error', () => process.exit(0))
      process.stdout.on('error', () => process.exit(0))
      lines(process.stdin, line => {
        if (!hello) { hello = parse(line) || {}; return dial(0) }
        if (!server) return waiting.push(line)
        if (!server.write(line + '\n')) { process.stdin.pause(); server.once('drain', () => process.stdin.resume()) }
      })
      function dial(tries) {
        if (closed) process.exit(0)  // a client that is gone must not turn up late and take over
        const c = net.connect(name(generations('sock')[0] || 0, 'sock'))
        let answered = false, failed = false
        c.on('connect', () => { if (closed) process.exit(0); c.write(control(hello)) })
        c.on('error', () => {
          if (answered) return process.exit(0)
          failed = true
          // Nobody there. A client that was connected before must hear that its agent is gone.
          if (!hello.first) { process.stdout.write(control({ walrus: 'gone' }), () => process.exit(0)); return }
          if (tries === 0 || tries === 70) {
            const err = fs.openSync(log, 'w', 0o600)
            cp.spawn(process.execPath, [file, 'serve', slot, agent, cwd, ...command], { detached: true, stdio: ['ignore', 'ignore', err] }).unref()
            fs.closeSync(err)
          }
          if (tries > 150) {
            try { process.stderr.write(fs.readFileSync(log, 'utf8').slice(-2000) + '\n') } catch {}
            process.stderr.write('walrus-error: The agent’s relay didn’t start on this device.\n', () => process.exit(90))
            return
          }
          setTimeout(() => dial(tries + 1), 100)
        })
        // Hung up on: an agent that was idle, or already stopping, and is gone by now.
        c.on('close', () => { if (!answered && !failed) setTimeout(() => dial(0), 50) })
        lines(c, line => {
          if (!answered) {
            answered = true
            server = c
            for (const l of waiting) c.write(l + '\n')
            if (closed) c.end()
            c.on('close', () => process.exit(0))
          }
          if (!process.stdout.write(line + '\n')) { c.pause(); process.stdout.once('drain', () => c.resume()) }
        })
      }
    }

    // One relay per conversation. The lock comes before the socket, the socket before the agent.
    let mine = 0
    function serve() {
      const began = Date.now()
      const answers = (n, yes, no) => {
        const c = net.connect(name(n, 'sock'))
        c.on('connect', () => { c.destroy(); yes() })
        c.on('error', no)
      }
      const contend = () => {
        const top = generations('lock')[0] || 0
        const next = () => {
          mine = top + 1
          try { fs.writeFileSync(name(mine, 'lock'), process.pid + '\n' + fs.realpathSync(cwd) + '\n', { flag: 'wx', mode: 0o600 }) } catch { process.exit(0) }
          start()
        }
        if (!top) return next()
        answers(top, () => process.exit(0), () => {
          let alive = false
          try { const pid = Number(fs.readFileSync(name(top, 'lock'), 'utf8').split('\n')[0]); alive = pid > 1 && (process.kill(pid, 0), true) } catch {}
          // One just starting, or one tidying up as it goes: either is settled in a moment.
          if (alive && Date.now() - began < 5000) return setTimeout(contend, 100)
          next()
        })
      }
      // Called with the socket open. Anyone who took over before that has a higher number; anyone
      // who tries after it finds us answering, so one of the two always gives way.
      serve.alone = then => {
        const others = [...new Set([...generations('lock'), ...generations('sock')])].filter(n => n !== mine)
        const yield_ = () => { for (const k of ['sock', 'lock']) try { fs.unlinkSync(name(mine, k)) } catch {} process.exit(0) }
        if (others.some(n => n > mine)) return yield_()
        const check = () => {
          const n = others.pop()
          if (n === undefined) return then()
          answers(n, yield_, () => { for (const k of ['sock', 'lock']) try { fs.unlinkSync(name(n, k)) } catch {} check() })
        }
        check()
      }
      contend()
    }

    // Opens the socket, makes sure of being alone, and only then runs the agent.
    function start() {
      const early = []
      const server = net.createServer(c => { if (server.agent) server.agent(c); else early.push(c) })
      server.on('error', e => { console.error(String(e)); try { fs.unlinkSync(name(mine, 'lock')) } catch {} process.exit(1) })
      server.listen(name(mine, 'sock'), () => serve.alone(() => {
        run_(server)
        for (const c of early) server.agent(c)
      }))
    }

    function run_(server) {
      const child = cp.spawn(command[0], command.slice(1), { cwd, detached: true, stdio: ['pipe', 'pipe', 'pipe'] })
      let client = null, conn = null, everAttached = false
      let out = [], seq = 0, got = 0            // to the client; from it
      let nextID = 1, calls = new Map()         // our request id -> the client's
      const asks = new Map()                    // the agent's open requests, by id
      let init = null, session = null, sessionID = null
      let turn = null                           // { item, started, lines, bytes, adopted, reply }
      let adopting = false, ended = false, exit = null, idle = null
      let held = 0, overflow = false            // bytes in `out`; some were dropped
      const stderr = []

      const busy = () => !exit && !!init && !!session && !!turn && !turn.reply
      function send(line) {
        seq++
        if (overflow) return
        out.push([seq, line]); held += size(line)
        if (conn) conn.write(seq + ' ' + line + '\n')
        // Nobody is reading, or not nearly fast enough. The turn itself is kept in `turn`.
        if (held > limit) { overflow = true; out = []; held = 0; if (conn) conn.destroy() }
      }
      function forget(n) { while (out.length && out[0][0] <= n) held -= size(out.shift()[1]) }
      function answer(id, result, error) {
        send(JSON.stringify(error ? { jsonrpc: '2.0', id, error } : { jsonrpc: '2.0', id, result }))
      }
      function toAgent(o) { if (!exit) child.stdin.write(JSON.stringify(o) + '\n') }

      // Nobody is connected: an idle agent goes after half an hour. One with something unseen
      // is kept, because its Mac may just be closed for a weekend.
      function detached() {
        clearTimeout(idle)
        if (conn) return
        idle = setTimeout(end, (busy() || out.length ? 72 * 60 : 30) * 60 * 1000)
      }

      function end() {
        if (ended) return
        ended = true
        // The socket stays until nothing of the agent is left, so the next one can't start
        // while this one still writes to the conversation.
        // Its process group has the tools it runs. Once it has exited the id can be someone else's.
        const stop = s => { if (!exit && child.pid) try { process.kill(-child.pid, s) } catch {} }
        const quit = () => { stop('SIGKILL'); for (const f of [name(mine, 'sock'), log, name(mine, 'lock')]) try { fs.unlinkSync(f) } catch {}
          // Said, not left to be guessed from the hang-up: whoever ended it may delete its folder now.
          if (conn) { conn.end(control({ walrus: 'ended' }), () => process.exit(0)); setTimeout(() => process.exit(0), 300) } else process.exit(0) }
        stop('SIGTERM')
        setTimeout(quit, exit ? 0 : 1000)
        child.on('close', quit)
      }

      function fromAgent(line) {
        const m = parse(line)
        if (!m) { if (!adopting) send(line); return }
        if (m.method !== undefined) {
          if (m.id !== undefined) asks.set(JSON.stringify(m.id), line)
          else if (turn && !turn.reply) keep(line)
          const u = (m.params || {}).update || {}
          if (session && u.sessionUpdate === 'current_mode_update' && session.modes) session.modes.currentModeId = u.currentModeId
          if (session && u.sessionUpdate === 'config_option_update' && u.configOptions) session.configOptions = u.configOptions
          if (!adopting) send(line)
          return
        }
        const call = calls.get(m.id)
        if (!call) return
        calls.delete(m.id)
        const r = m.result
        if (r) {
          if (call.method === 'initialize') init = r
          if (/^session\/(new|load|resume|fork)$/.test(call.method)) { session = r; sessionID = r.sessionId || call.params.sessionId }
          if (session) {
            if (call.method === 'session/set_mode' && session.modes) session.modes.currentModeId = call.params.modeId
            if (call.method === 'session/set_model' && session.models) session.models.currentModelId = call.params.modelId
            if (/^session\/set_(config_option|model)$/.test(call.method) && r.configOptions) session.configOptions = r.configOptions
          }
          // What the user said mid-turn is part of the turn another client will be shown.
          if (call.method === '_session/steering' && r.outcome === 'injected' && turn && !turn.reply) {
            if (call.item) turn.steers.push(call.item)
            for (const content of call.params.prompt || []) {
              keep(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: sessionID, update: { sessionUpdate: 'user_message_chunk', content } } }))
            }
          }
        }
        if (turn && turn.call === m.id) {
          turn.reply = { result: r, error: m.error }
          for (const k of asks.keys()) asks.delete(k)
          if (turn.adopted) { if (!adopting) finishAdopted() } else answer(call.id, r, m.error)
          if (!conn) detached()
          return
        }
        if (call.client === client) answer(call.id, r, m.error)
      }
      function finishAdopted() {
        send(JSON.stringify({ jsonrpc: '2.0', method: '_walrus/turn_ended', params: turn.reply }))
      }
      function keep(line) {
        turn.lines.push(line); turn.bytes += size(line)
        // Enough for any real turn; past it the oldest output goes, never the newest.
        while (turn.bytes > limit / 2 && turn.lines.length > 1) turn.bytes -= size(turn.lines.shift())
      }

      function fromClient(line) {
        const m = parse(line)
        if (!m) return
        if (m.method === undefined) { asks.delete(JSON.stringify(m.id)); return toAgent(m) }
        if (m.id === undefined) {
          if (m.method !== '_walrus/ready') return toAgent(m)
          // It has put its transcript back to where this turn began.
          if (!adopting) return
          adopting = false
          if (turn) { for (const l of turn.lines) send(l) }
          if (turn && turn.reply) finishAdopted(); else for (const l of asks.values()) send(l)
          return
        }
        if (adopting) {
          if (m.method === 'initialize') return answer(m.id, init)
          if (m.method === 'session/load' || m.method === 'session/new') {
            const walrus = turn ? { turn: { item: turn.item, steers: turn.steers, started: turn.started } } : {}
            answer(m.id, { ...session, sessionId: sessionID, _meta: { ...(session._meta || {}), walrus } })
            return
          }
        }
        const params = m.params || {}
        const id = nextID++
        // Which bubble it is: for us, not the agent.
        const { item } = (params._meta || {}).walrus || {}
        if (params._meta) { delete params._meta.walrus; if (!Object.keys(params._meta).length) delete params._meta }
        calls.set(id, { id: m.id, client, method: m.method, params, item })
        // Until this, the prompt is only in the pipes between us and may never arrive.
        if (item) send(JSON.stringify({ jsonrpc: '2.0', method: '_walrus/received', params: { item } }))
        if (m.method === 'session/prompt') turn = { call: id, item, steers: [], started: Date.now(), lines: [], bytes: 0 }
        toAgent({ ...m, id, params })
      }

      lines(child.stdout, fromAgent)
      lines(child.stderr, l => { stderr.push(l.slice(0, 2000)); if (stderr.length > 40) stderr.shift() })
      child.stdin.on('error', () => {})
      child.on('error', e => { stderr.push(String(e.message)); gone(127) })
      const status = (code, signal) => code === null ? 128 + (os.constants.signals[signal] || 0) : code
      child.on('close', (code, signal) => gone(status(code, signal)))
      // Something it started can hold its output open for ever.
      child.on('exit', (code, signal) => setTimeout(() => gone(status(code, signal)), 2000))
      for (const s of ['SIGTERM', 'SIGINT']) process.on(s, end)
      process.on('SIGHUP', () => {})
      function gone(code) {
        if (exit || ended) return
        exit = { code }
        send(JSON.stringify({ walrus: 'exit', code, stderr }))
        clearTimeout(idle)
        idle = setTimeout(end, 72 * 3600 * 1000)
      }

      server.agent = c => {
        let greeted = false
        c.on('error', () => {})
        lines(c, line => {
          if (!greeted) {
            const h = parse(line) || {}
            if (h.walrus !== 'hello') return c.destroy()
            if (ended) return  // hung up on when this exits
            // Started for one agent and reached by another: the user switched in between.
            if (!everAttached && h.agent !== agent) return end()
            if (h.client !== client && everAttached) {
              // Back after another client took over: it doesn't get to take it back.
              if (!h.first) { c.end(control({ walrus: 'taken' })); return }
              // The user has moved the conversation to another agent since.
              if (!busy() || h.agent !== agent) { if (conn) conn.write(control({ walrus: 'taken' })); return end() }
            }
            if (overflow && h.client === client) { c.end(control({ walrus: 'overflow' })); return }
            greeted = true
            const old = conn
            if (h.client !== client) {
              if (everAttached) {
                if (old) old.write(control({ walrus: 'taken' }))
                adopting = true; out = []; held = 0; overflow = false; seq = 0; got = 0
                if (turn) turn.adopted = true
              }
              client = h.client
            }
            if (old) old.end()
            conn = c; everAttached = true
            clearTimeout(idle)
            forget(h.seen)
            c.write(control({ walrus: 'attached', got }))
            for (const [n, l] of out) c.write(n + ' ' + l + '\n')
            return
          }
          if (c !== conn) return
          if (line[0] === '{') {
            const m = parse(line) || {}
            if (m.walrus === 'end') return end()
            if (m.walrus === 'ack') forget(m.seen)
            return
          }
          const at = line.indexOf(' '), n = Number(line.slice(0, at))
          if (!(n > got)) return  // resent, and already here
          got = n
          c.write(control({ walrus: 'ack', got }))
          fromClient(line.slice(at + 1))
        })
        c.on('close', () => { if (c === conn) { conn = null; detached() } })
      }
      detached()
    }

    if (role === 'serve') serve(); else attach()
    """#
}
