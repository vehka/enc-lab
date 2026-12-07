-- enc-lab
-- encoder drift & bounce lab
-- v0.2.0 @vehka
-- github.com/vehka/enc-lab
--
-- measures what the encoders
-- send (kernel) and what Lua
-- gets (norns), with a guided
-- before/after test protocol
--
-- HOME: E2 select, K3 open
-- RUN: keys only; K3 start/
--   done/next, K2 back/redo,
--   hold K2 to quit the run
-- LIVE: K3 reset, K2 home
-- SUMMARY: E2 select, K3 open
-- E1: page (not in LIVE/RUN)

local capture = include('lib/capture')
local metrics = include('lib/metrics')
local protocol = include('lib/protocol')
local session = include('lib/session')
local compare = include('lib/compare')
local view = include('lib/view')
local textentry = require 'textentry'

local VERSION = '0.2.0'
local FPS = 15
local HOLD_S = 1.0

local app = {
  version = VERSION,
  capture = capture,
  page = 'home',
  home_sel = 1,
  n_knobs = 3,
  hostname = '?',
  norns_version = '?',
  live = {},
  live_layer = 'norns',
  run = nil,
  sessions = {list = {}, sel = 1, a = nil, b = nil},
  summary_view = nil,
  compare = {},
  last_session = nil,
}

local sessions_root
local dirty = true
local ui_clock
local nav_acc = {0, 0, 0, 0}
local k2_down_at = nil

-- ---------------------------------------------------------------- helpers

local function read_line(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local l = f:read('l')
  f:close()
  return l
end

local function knob_count()
  local n = capture.kernel.n_knobs
  if n and n > 0 then return n end
  if util.file_exists('/dev/input/by-path/platform-soc:knob4-event') then return 4 end
  return 3
end

local function reset_live()
  for k = 1, 4 do
    app.live[k] = {net = 0, rev = 0, fast = 0, ticks = {}, last_t = nil, last_dir = nil,
      last_gap_us = nil, flash_until = nil}
  end
end

local function live_update(e)
  local s = app.live[e.k]
  if not s then return end
  local d = e.v > 0 and 1 or -1
  local tick = {t = e.t, v = e.v}
  if s.last_t then
    s.last_gap_us = e.t - s.last_t
    if s.last_dir and s.last_dir ~= d then
      s.rev = s.rev + 1
      tick.rev = true
      if s.last_gap_us < params:get('enclab_bounce_ms') * 1000 then
        s.fast = s.fast + 1
        tick.fast = true
        s.flash_until = e.t + 300000
      end
    end
  end
  s.net = s.net + e.v
  s.last_t = e.t
  s.last_dir = d
  table.insert(s.ticks, tick)
  if #s.ticks > 400 then table.remove(s.ticks, 1) end
end

local function set_page(p)
  app.page = p
  dirty = true
end

-- encoders move menus one item per 2 steps (~1/20 turn), not per step
local function nav_delta(n, d)
  nav_acc[n] = nav_acc[n] + d
  local moves = 0
  while nav_acc[n] >= 2 do nav_acc[n] = nav_acc[n] - 2; moves = moves + 1 end
  while nav_acc[n] <= -2 do nav_acc[n] = nav_acc[n] + 2; moves = moves - 1 end
  return moves
end

-- ---------------------------------------------------------------- sessions

local function refresh_sessions()
  app.sessions.list = session.list(sessions_root)
  local s = app.sessions
  if s.sel > #s.list then s.sel = math.max(1, #s.list) end
  app.last_session = s.list[1]
end

local function open_summary(id)
  local dir = sessions_root .. id .. '/'
  local s = session.load_summary(dir)
  if not s then return end
  -- rows: the per-encoder table, each phase, then notes
  local rows = {{kind = 'table', tag = 'table', line = 'key numbers per encoder'}}
  for _, tag in ipairs(s.order) do
    local p = s.phases[tag]
    if p then
      table.insert(rows, {kind = 'phase', tag = tag, phase = p,
        level = p.verdict and p.verdict.level or '',
        line = p.verdict and p.verdict.lines and p.verdict.lines[1] or ''})
    end
  end
  local notes = session.read_notes(dir)
  notes = notes and notes:gsub('%s+$', '') or ''
  table.insert(rows, {kind = 'notes', tag = 'notes', line = notes ~= '' and notes or '(none)'})
  app.summary_view = {id = id, dir = dir, summary = s, rows = rows, sel = 1, notes = notes}
  set_page('summary')
end

-- a scrollable page of text lines (phase detail) or the per-encoder table
local function open_detail(row)
  local v = app.summary_view
  if row.kind == 'table' then
    app.detail = {title = v.id, table = compare.table(v.summary), scroll = 1}
  else
    app.detail = {title = row.tag, level = row.level,
      lines = metrics.describe(row.phase, v.summary.meta.n_knobs), scroll = 1}
  end
  set_page('detail')
end

local function build_compare()
  local s = app.sessions
  app.compare = {}
  if not (s.a and s.b) then return end
  local a = session.load_summary(sessions_root .. s.a .. '/')
  local b = session.load_summary(sessions_root .. s.b .. '/')
  if not (a and b) then return end
  app.compare = {a_id = s.a, b_id = s.b, rows = compare.rows(a, b), sel = 1}
end

-- ---------------------------------------------------------------- run

local function phase_duration(phase)
  local d = phase.duration
  if type(d) == 'string' then
    if d == 'enclab_idle_s' then
      return ({60, 120, 300})[params:get(d)]
    end
    return params:get(d)
  end
  return d or 10
end

-- What a full turn of this knob measured slowly: ccw is checked against cw,
-- the fast count against the mean of both. nil before any slow turn.
local function expected_steps_per_turn(summary, step)
  local k = step.knob
  local ids = step.phase.id == 'ccw' and {'cw'} or
    (step.phase.id == 'fcount' and {'cw', 'ccw'} or {})
  local n, total = 0, 0
  for _, id in ipairs(ids) do
    local p = summary.phases[id .. '.' .. k]
    local d = p and p.derived and p.derived[k]
    if d and d.steps_per_turn and d.steps_per_turn > 0 then
      n = n + 1
      total = total + d.steps_per_turn
    end
  end
  return n > 0 and total / n or nil
end

local function new_summary(label)
  local k = capture.kernel
  return {
    meta = {
      format = session.FORMAT, label = label, date = os.date('%Y-%m-%d %H:%M:%S'),
      hostname = app.hostname, version = app.norns_version,
      platform = norns.platform, is_shield = norns.is_shield,
      knob_names = k.names, n_knobs = app.n_knobs,
      fcount_turns = params:get('enclab_fcount_turns'), bounce_ms = params:get('enclab_bounce_ms'),
      protocol = params:string('enclab_protocol'), phases_run = {},
      helper = capture.kernel_on(), helper_mode = k.mode or '',
      kernel_clock = k.clock or '', script_version = VERSION, status = 'incomplete',
    },
    phases = {},
    order = {},
  }
end

local function save_run()
  local r = app.run
  if not r or not r.session then return end
  -- the helper reports its clock after the first event, often after the run started
  r.summary.meta.kernel_clock = capture.kernel.clock or r.summary.meta.kernel_clock
  r.session:flush()
  r.session:save_summary(r.summary)
end

local function end_run(status)
  local r = app.run
  if not r then return end
  r.summary.meta.status = status
  r.summary.meta.ended = os.date('%Y-%m-%d %H:%M:%S')
  save_run()
  refresh_sessions()
end

local function start_run(label)
  local mode = params:string('enclab_protocol')
  local s, err = session.new(sessions_root, label)
  if not s then
    print('enc-lab: cannot create session: ' .. tostring(err))
    return
  end
  local run = {session = s, summary = new_summary(s.label), pending = nil, menu_seen = false}
  run.t0_us = capture.t_us_now()
  run.runner = protocol.runner({
    steps = protocol.steps(mode, app.n_knobs),
    now = util.time,
    duration = phase_duration,
    finish = function(step, events, t0, t1)
      local bounce_us = params:get('enclab_bounce_ms') * 1000
      local layers = {norns = metrics.compute(events.norns, bounce_us, app.n_knobs)}
      if run.summary.meta.helper then
        layers.kernel = metrics.compute(events.kernel, bounce_us, app.n_knobs)
      end
      local lat = nil
      -- the helper converts monotonic evdev stamps to realtime, so any known clock lines up
      if layers.kernel and capture.kernel.clock then
        lat = metrics.latency(events.kernel, events.norns)
      end
      local turns = protocol.turns(step.phase, params:get('enclab_fcount_turns'))
      local expected = nil
      if turns and step.knob then
        local spt = expected_steps_per_turn(run.summary, step)
        if spt then expected = {[step.knob] = math.floor(spt * turns + 0.5)} end
      end
      local derived = metrics.derive(layers, {
        kind = step.phase.kind, dir = step.phase.dir, turns = turns,
        expected = expected, lat = lat})
      if (capture.kernel.mode or ''):sub(1, 5) == 'fake-' then
        -- synthetic kernel events never reach enc(): drops would be meaningless
        for _, d in pairs(derived) do d.drop_rate = nil end
      end
      local measured = layers.kernel or layers.norns
      local v = metrics.verdict(step.phase.kind, step.knob, measured, derived)
      if run.menu_seen and layers.kernel then
        table.insert(v.lines, 'menu was open: norns layer partial')
      end
      run.pending = {
        step = step, events = events,
        phase = {
          id = step.phase.id, kind = step.phase.kind, knob = step.knob,
          t_start_us = math.floor((t0 - capture.epoch) * 1e6) - run.t0_us,
          t_end_us = math.floor((t1 - capture.epoch) * 1e6) - run.t0_us,
          duration_s = t1 - t0, layers = layers, derived = derived, verdict = v,
          menu_seen = run.menu_seen or nil,
        },
      }
      run.menu_seen = false
      dirty = true
      return v
    end,
    accept = function(step)
      local p = run.pending
      if not p or p.step ~= step then return end
      for _, layer in ipairs({'kernel', 'norns'}) do
        if layer == 'norns' or run.summary.meta.helper then
          local shifted = {}
          for i, e in ipairs(p.events[layer]) do
            shifted[i] = {k = e.k, v = e.v, t = e.t - run.t0_us}
          end
          run.session:add_events(layer, step.tag, shifted)
        end
      end
      if not run.summary.phases[step.tag] then
        table.insert(run.summary.order, step.tag)
        table.insert(run.summary.meta.phases_run, step.tag)
      end
      run.summary.phases[step.tag] = p.phase
      run.pending = nil
      save_run()
    end,
    done = function()
      end_run('complete')
    end,
  })
  local step = run.runner:step()
  run.instruction = protocol.instruction(step, params:get('enclab_fcount_turns'))
  run.live_count = function()
    local st = run.runner:step()
    local layer = run.summary.meta.helper and 'kernel' or 'norns'
    local net, steps = 0, 0
    for _, e in ipairs(run.runner.events[layer]) do
      if st.knob == nil or e.k == st.knob then
        net = net + e.v
        steps = steps + math.abs(e.v)
      end
    end
    local turns = protocol.turns(st.phase, params:get('enclab_fcount_turns'))
    if turns then
      -- no step target on screen: stop at the mark, not at a number
      return string.format('%+d', net), turns == 1 and '1 turn' or (turns .. ' turns')
    end
    return tostring(steps), 'steps'
  end
  run.layer_text = function()
    local ev = run.runner.events
    if run.summary.meta.helper then
      return string.format('kernel %d ev  norns %d ev', #ev.kernel, #ev.norns)
    end
    return string.format('norns %d ev  (kernel off)', #ev.norns)
  end
  app.run = run
  set_page('run')
end

local function begin_new_run()
  local default = app.hostname .. '-before'
  textentry.enter(function(txt)
    if txt then start_run(txt) end
    dirty = true
  end, default, 'session label')
end

-- ---------------------------------------------------------------- params

local function add_params()
  params:add_group('enclab', 'ENC-LAB', 10)
  params:add_number('enclab_fcount_turns', 'fast count turns', 1, 10, 2)
  params:add_number('enclab_bounce_ms', 'bounce threshold ms', 1, 50, 10)
  params:add_option('enclab_protocol', 'protocol', {'quick', 'full'}, 1)
  params:add_option('enclab_idle_s', 'idle duration', {'60 s', '120 s', '300 s'}, 1)
  params:add_number('enclab_touch_s', 'touch duration s', 5, 60, 15)
  params:add_number('enclab_fast_s', 'fast duration s', 5, 60, 10)
  params:add_number('enclab_tap_s', 'tap duration s', 5, 60, 10)
  params:add_separator('enclab_helper_sep', 'kernel helper (reload)')
  params:add_option('enclab_helper', 'helper', {'auto', 'manual', 'off'}, 1)
  params:add_number('enclab_helper_port', 'helper port', 1024, 65535, 10112)
end

-- ---------------------------------------------------------------- lifecycle

function init()
  sessions_root = norns.state.data .. 'sessions/'
  util.make_dir(sessions_root)
  session.fs.mkdir = util.make_dir
  session.fs.list = util.scandir

  add_params()
  params:default()  -- settings from the last-used PSET (if any), then bang

  app.hostname = read_line('/etc/hostname') or 'norns'
  app.norns_version = read_line(_path.home .. '/version.txt') or '?'

  -- the norns layer = what matron delivers: no acceleration, 1 step = 1 call
  norns.enc.accel(0, false)
  norns.enc.sens(0, 1)

  reset_live()
  capture.on_event = function(layer, e)
    local primary = capture.kernel_on() and 'kernel' or 'norns'
    app.live_layer = primary
    if layer == primary then live_update(e) end
    if app.run and app.page == 'run' then app.run.runner:event(layer, e) end
    dirty = true
  end
  capture.on_status = function()
    app.n_knobs = knob_count()
    dirty = true
  end
  osc.event = function(path, args, from) capture.handle_osc(path, args, from) end
  capture.init({
    port = params:get('enclab_helper_port'),
    mode = params:string('enclab_helper'),
    script_dir = norns.state.path,
  })
  app.n_knobs = knob_count()
  refresh_sessions()

  local frame = 0
  ui_clock = clock.run(function()
    while true do
      clock.sleep(1 / FPS)
      frame = frame + 1
      local r = app.run and app.run.runner
      if r then
        if r.state == 'capture' and norns.menu.status() then app.run.menu_seen = true end
        if r:tick() then dirty = true end
        if app.page == 'run' and (r.state == 'capture' or r.state == 'settle') then dirty = true end
      end
      if app.page == 'live' then dirty = true end
      if dirty then
        dirty = false
        redraw()
      end
    end
  end)
end

-- ---------------------------------------------------------------- input

local page_cycle = {'home', 'sessions', 'compare'}

local function cycle_page(d)
  local i = 1
  for j, p in ipairs(page_cycle) do if p == app.page then i = j end end
  i = util.wrap(i + d, 1, #page_cycle)
  if page_cycle[i] == 'compare' then build_compare() end
  if page_cycle[i] == 'sessions' then refresh_sessions() end
  set_page(page_cycle[i])
end

function enc(n, d)
  capture.handle_enc(n, d)
  local p = app.page
  if p == 'live' or p == 'run' then return end -- encoders are under test here
  local m = nav_delta(n, d)
  if m == 0 then return end
  if n == 1 then
    cycle_page(m)
  elseif n == 2 then
    if p == 'home' then
      app.home_sel = util.clamp(app.home_sel + m, 1, #view.home_items)
    elseif p == 'sessions' then
      app.sessions.sel = util.clamp(app.sessions.sel + m, 1, math.max(1, #app.sessions.list))
    elseif p == 'summary' then
      local v = app.summary_view
      v.sel = util.clamp(v.sel + m, 1, math.max(1, #v.rows))
    elseif p == 'detail' then
      local dt = app.detail
      local n = dt.table and #dt.table.rows or #dt.lines
      dt.scroll = util.clamp(dt.scroll + m, 1, math.max(1, n))
    elseif p == 'compare' and app.compare.rows then
      app.compare.sel = util.clamp(app.compare.sel + m, 1, math.max(1, #app.compare.rows))
    end
  end
  dirty = true
end

local function run_key(n, z)
  local run = app.run
  local r = run.runner
  if n == 2 then
    if z == 1 then k2_down_at = util.time(); return end
    local held = k2_down_at and (util.time() - k2_down_at) or 0
    k2_down_at = nil
    if r.state == 'done' then
      app.run = nil
      set_page('home')
    elseif held >= HOLD_S then
      end_run('incomplete')
      app.run = nil
      set_page('home')
    else
      r:key(2)
    end
  elseif n == 3 and z == 1 then
    if r.state == 'done' then
      local id = run.session.id
      app.run = nil
      open_summary(id)
      return
    end
    r:key(3)
  end
  if app.run and r.state ~= 'done' then
    run.instruction = protocol.instruction(r:step(), params:get('enclab_fcount_turns'))
  end
  dirty = true
end

function key(n, z)
  local p = app.page
  if p == 'run' then return run_key(n, z) end
  if z ~= 1 then return end
  if p == 'home' then
    if n == 3 then
      local item = view.home_items[app.home_sel]
      if item == 'new run' then begin_new_run()
      elseif item == 'live' then reset_live(); set_page('live')
      elseif item == 'sessions' then refresh_sessions(); set_page('sessions')
      elseif item == 'compare' then build_compare(); set_page('compare') end
    end
  elseif p == 'live' then
    if n == 2 then set_page('home')
    elseif n == 3 then reset_live() end
  elseif p == 'sessions' then
    local s = app.sessions
    local id = s.list[s.sel]
    if not id then return end
    if n == 3 then
      open_summary(id)
    elseif n == 2 then
      -- first mark is A, the next B; pressing again moves A -> B -> unmarked
      if s.a == id then s.a = nil; s.b = id
      elseif s.b == id then s.b = nil
      elseif not s.a then s.a = id
      else s.b = id end
    end
  elseif p == 'summary' then
    if n == 2 then set_page('sessions')
    elseif n == 3 then
      local v = app.summary_view
      local row = v.rows[v.sel]
      if row.kind == 'notes' then
        textentry.enter(function(txt)
          if txt then
            session.write_notes(v.dir, txt)
            v.notes = txt
            row.line = txt ~= '' and txt or '(none)'
          end
          dirty = true
        end, v.notes, 'notes')
      else
        open_detail(row)
      end
    end
  elseif p == 'detail' then
    local dt = app.detail
    if n == 2 then
      if dt.popup then dt.popup = false else set_page('summary') end
    elseif n == 3 and dt.table then
      dt.popup = not dt.popup
    end
  elseif p == 'compare' then
    if n == 2 then set_page('sessions') end
  end
  dirty = true
end

-- ---------------------------------------------------------------- screen

function redraw()
  screen.clear()
  screen.font_face(1)
  screen.font_size(8)
  local p = app.page
  if p == 'home' then view.home(app)
  elseif p == 'live' then view.live(app, capture.t_us_now())
  elseif p == 'run' and app.run then
    view.run(app, math.floor(util.time() * 2) % 2 == 0)
  elseif p == 'sessions' then view.sessions(app)
  elseif p == 'summary' and app.summary_view then view.summary(app)
  elseif p == 'detail' and app.detail then view.detail(app)
  elseif p == 'compare' then view.compare(app)
  end
  screen.update()
end

function cleanup()
  if ui_clock then clock.cancel(ui_clock); ui_clock = nil end
  if app.run and app.run.runner.state ~= 'done' then end_run('incomplete') end
  capture.stop()
  -- SLEEP runs cleanup without Script.clear(): restore the defaults ourselves
  norns.enc.accel(0, true)
  norns.enc.sens(0, 2)
end

-- for the REPL: print state that lives in locals
function enclab_status()
  local k = capture.kernel
  print('page', app.page, 'knobs', app.n_knobs, 'kernel', k.status, k.mode, k.clock, k.reason)
  local nets = {}
  for i = 1, app.n_knobs do nets[i] = app.live[i].net end
  print('live net', table.concat(nets, ' '))
  if app.run then
    local r = app.run.runner
    print('run', app.run.session.id, r.i .. '/' .. #r.steps, r.state)
  end
end

-- for the REPL: start a run without the label dialog (fake-mode tests)
function enclab_test_run(label, protocol_mode)
  if protocol_mode then params:set('enclab_protocol', protocol_mode == 'full' and 2 or 1) end
  start_run(label or 'test')
end
