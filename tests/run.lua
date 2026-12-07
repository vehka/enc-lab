-- Desktop tests for the pure enc-lab modules. Run from the project root:
--   lua5.3 tests/run.lua

package.path = './?.lua;' .. package.path
local metrics = require('lib.metrics')
local compare = require('lib.compare')
local session = require('lib.session')
local protocol = require('lib.protocol')

local passed, failed = 0, 0
local function check(name, cond, detail)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print('FAIL ' .. name .. (detail and (': ' .. tostring(detail)) or ''))
  end
end
local function eq(name, got, want)
  check(name, got == want, string.format('got %s, want %s', tostring(got), tostring(want)))
end

local MS = 1000

-- ---------------------------------------------------------------- fixtures

-- clean turn: n detents, 2 steps each, 100 ms apart, 5 ms within a detent
local function clean_turn(knob, detents, dir, t0)
  local ev, t = {}, t0 or 0
  for _ = 1, detents do
    t = t + 100 * MS
    table.insert(ev, {k = knob, v = dir, t = t})
    t = t + 5 * MS
    table.insert(ev, {k = knob, v = dir, t = t})
  end
  return ev
end

-- ---------------------------------------------------------------- metrics

do
  local ev = clean_turn(2, 20, 1)
  local m = metrics.compute(ev, 10 * MS, 4)
  eq('clean plus', m[2].plus, 40)
  eq('clean minus', m[2].minus, 0)
  eq('clean rev', m[2].rev, 0)
  eq('clean min gap', m[2].min_gap_us, 5 * MS)
  eq('silent knob present', m[4].events, 0)
  eq('hist 3-10ms', m[2].hist[3], 20)
  eq('hist 30-100ms', m[2].hist[5], 0)
  eq('hist >=100ms', m[2].hist[6], 19) -- 100 ms between detents is the open bucket
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, detents = 20})
  eq('spd', d[2].steps_per_detent, 2.0)
  eq('error', d[2].error, 0)
  local v = metrics.verdict('count', 2, m, d)
  eq('clean verdict', v.level, 'ok')
  check('clean verdict text', v.lines[1]:find('40 net, 2/detent, 0 rev %- OK'), v.lines[1])
end

do -- gap of 95 ms lands in 30-100
  local m = metrics.compute({{k = 1, v = 1, t = 0}, {k = 1, v = 1, t = 95 * MS}}, 10 * MS)
  eq('hist 95ms', m[1].hist[5], 1)
end

do -- bounce burst: + - + within 2 ms
  local ev = {
    {k = 1, v = 1, t = 0}, {k = 1, v = -1, t = 1 * MS}, {k = 1, v = 1, t = 2 * MS},
    {k = 1, v = 1, t = 50 * MS},
  }
  local m = metrics.compute(ev, 10 * MS, 3)
  eq('bounce rev', m[1].rev, 2)
  eq('bounce fast rev', m[1].fast_rev, 2)
  eq('bounce net', m[1].net, 2)
  local v = metrics.verdict('fast', 1, m, {})
  eq('bounce verdict', v.level, 'fail')
  check('bounce word', v.lines[1]:find('BOUNCE'), v.lines[1])
end

do -- idle drift
  local m = metrics.compute({{k = 3, v = -1, t = 30000 * MS}}, 10 * MS, 4)
  local v = metrics.verdict('idle', nil, m, {})
  eq('drift verdict', v.level, 'fail')
  check('drift text', v.lines[1]:find('E3 1 %- DRIFT'), v.lines[1])
  local clean = metrics.verdict('idle', nil, metrics.compute({}, 10 * MS, 4), {})
  eq('idle clean', clean.level, 'ok')
end

do -- a missed step and a wrong-direction step in a counted turn
  local ev = clean_turn(1, 20, -1)
  table.remove(ev, 7)
  local m = metrics.compute(ev, 10 * MS, 3)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = -1, detents = 20})
  eq('missed error', d[1].error, -1)
  local v = metrics.verdict('count', 1, m, d)
  eq('missed level', v.level, 'warn')
  check('missed word', v.lines[1]:find('MISSED'), v.lines[1])

  -- mid-motion wrong-direction step (5 ms after the last step): contact trouble
  local mid = clean_turn(1, 20, -1)
  table.insert(mid, 10, {k = 1, v = 1, t = mid[9].t + 2 * MS})
  table.insert(mid, 11, {k = 1, v = -1, t = mid[9].t + 4 * MS})
  m = metrics.compute(mid, 1 * MS, 3)
  d = metrics.derive({kernel = m}, {kind = 'count', dir = -1, detents = 20})
  eq('mid wrong other', d[1].wrong_other, 1)
  eq('mid net still exact', d[1].error, 0)
  v = metrics.verdict('count', 1, m, d)
  eq('wrong dir level', v.level, 'fail')
  check('wrong dir word', v.lines[1]:find('WRONG DIR'), v.lines[1])
end

do -- other knobs moving during a targeted phase
  local ev = clean_turn(2, 5, 1)
  table.insert(ev, {k = 4, v = 1, t = 1})
  local m = metrics.compute(ev, 10 * MS, 4)
  local v = metrics.verdict('fast', 2, m, {})
  eq('others level', v.level, 'warn')
  check('others text', v.lines[2] and v.lines[2]:find('E4 %+1'), v.lines[2])
end

do -- matron drops and latency
  local k = clean_turn(1, 10, 1)
  local n = {}
  for i, e in ipairs(k) do
    if i % 4 ~= 0 then table.insert(n, {k = 1, v = e.v, t = e.t + 300}) end
  end
  local km = metrics.compute(k, 10 * MS, 1)
  local nm = metrics.compute(n, 10 * MS, 1)
  local rate = metrics.drop_rate(km[1], nm[1])
  eq('drop rate', rate, 0.25)
  local lat = metrics.latency(k, n)
  eq('latency p50', lat[1].p50, 300)
  eq('latency n', lat[1].n, #n)
  local d = metrics.derive({kernel = km, norns = nm}, {kind = 'fast', lat = lat})
  local v = metrics.verdict('fast', 1, km, d)
  eq('drop warn', v.level, 'warn')
  check('drop text', v.lines[#v.lines]:find('matron drop: E1 25%%'), v.lines[#v.lines])
end

do -- a regrip halfway: pause, nudge back 1 step, then turn it forward again
  local ev = clean_turn(2, 10, 1)
  local t = ev[#ev].t + 400 * MS            -- hand lets go and regrips
  table.insert(ev, {k = 2, v = -1, t = t})  -- the new grip pulls it back a step
  t = t + 250 * MS
  table.insert(ev, {k = 2, v = 1, t = t})   -- turning again redoes that step
  for _, e in ipairs(clean_turn(2, 10, 1, t)) do table.insert(ev, e) end
  local m = metrics.compute(ev, 10 * MS, 4)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, detents = 20})
  eq('regrip wrong', d[2].wrong, 1)
  eq('regrip wrong ignored', d[2].wrong_regrip, 1)
  eq('regrip wrong other', d[2].wrong_other, 0)
  eq('regrip net exact', d[2].net, 40)
  eq('regrip spd', d[2].steps_per_detent, 2.0)
  local v = metrics.verdict('count', 2, m, d)
  eq('regrip verdict ok', v.level, 'ok')
  check('regrip note', v.lines[#v.lines]:find('back at regrips'), v.lines[#v.lines])
  eq('paused rev', m[2].paused_rev, 2)
  local sv = metrics.verdict('slow', 2, m, d)
  eq('slow ignores paused rev', sv.level, 'ok')
end

do -- a backwards nudge when first gripping counts as a regrip too
  local ev = {{k = 1, v = -1, t = 0}}
  for _, e in ipairs(clean_turn(1, 20, 1, 300 * MS)) do table.insert(ev, e) end
  table.insert(ev, {k = 1, v = 1, t = ev[#ev].t + 100 * MS})
  local m = metrics.compute(ev, 10 * MS, 1)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, detents = 20})
  eq('start nudge ignored', d[1].wrong_other, 0)
  eq('start nudge net', d[1].net, 40)
  eq('start nudge verdict', metrics.verdict('count', 1, m, d).level, 'ok')
end

-- ---------------------------------------------------------------- protocol

do
  local quick = protocol.steps('quick', 4)
  eq('quick steps', #quick, 1 + 4 * 3)
  eq('quick first', quick[1].tag, 'idle')
  eq('quick second', quick[2].tag, 'cw.1')
  local full = protocol.steps('full', 3)
  eq('full steps', #full, 1 + 3 * 5 + 1)
  local lines = protocol.instruction(quick[2], 20)
  eq('instruction', lines[1] .. '|' .. lines[2], 'turn E1 clockwise|20 detents, slowly')

  local t = 0
  local finished, accepted, done = 0, {}, false
  local r = protocol.runner({
    steps = protocol.steps('quick', 1),
    now = function() return t end,
    duration = function() return 60 end,
    finish = function() finished = finished + 1; return {level = 'ok', lines = {}} end,
    accept = function(step) table.insert(accepted, step.tag) end,
    done = function() done = true end,
  })
  r:key(3); eq('idle settles', r.state, 'settle')
  check('no capture while settling', not r:event('kernel', {k = 1, v = 1, t = 0}))
  t = 3; r:tick(); eq('idle captures', r.state, 'capture')
  check('capture records', r:event('kernel', {k = 1, v = 1, t = 0}))
  t = 30; r:key(3); eq('timed ignores K3', r.state, 'capture')
  t = 63; r:tick(); eq('idle verdict', r.state, 'verdict')
  r:key(2); eq('redo', r.state, 'intro'); eq('redo stays', r.i, 1)
  r:key(3); t = 66; r:tick(); t = 126; r:tick()
  eq('finished twice', finished, 2)
  r:key(3); eq('next step', r.i, 2); eq('accepted idle', accepted[1], 'idle')
  r:key(2); eq('back', r.i, 1)
  r:key(3); r:key(2); eq('cancel settle', r.state, 'intro')
  r.i = 2
  r:key(3); eq('count captures at once', r.state, 'capture')
  r:key(3); eq('count done by K3', r.state, 'verdict')
  r:key(3) -- ccw
  r:key(3); r:key(3); r:key(3) -- fast
  r:key(3); t = 200; r:tick(); r:key(3)
  eq('done', r.state, 'done'); check('done callback', done)
  eq('accepted all', table.concat(accepted, ','), 'idle,cw.1,ccw.1,fast.1')
end

-- ---------------------------------------------------------------- session

local tmp = os.getenv('TMPDIR') or '/tmp'
local root = tmp .. '/enclab-test-' .. os.time() .. '-' .. math.random(1e6) .. '/'
os.execute('mkdir -p "' .. root .. '"')

local function summary_for(label, idle_steps, fast_rev, spd_steps)
  local s = {
    meta = {format = 1, label = label, n_knobs = 2, helper = true, detents = 20, status = 'complete'},
    phases = {}, order = {},
  }
  local function add(tag, id, knob, kernel_ev, norns_ev, opts)
    local km = metrics.compute(kernel_ev, 10 * MS, 2)
    local nm = metrics.compute(norns_ev or kernel_ev, 10 * MS, 2)
    opts = opts or {}
    opts.kind = protocol.by_id[id].kind
    opts.detents = 20
    s.phases[tag] = {id = id, knob = knob, layers = {kernel = km, norns = nm},
      derived = metrics.derive({kernel = km, norns = nm}, opts)}
    table.insert(s.order, tag)
  end
  local idle = {}
  for i = 1, idle_steps do table.insert(idle, {k = 1, v = 1, t = i * 1000 * MS}) end
  add('idle', 'idle', nil, idle)
  local cw = clean_turn(1, 20, 1)
  for _ = 1, 40 - spd_steps do table.remove(cw) end
  add('cw.1', 'cw', 1, cw, nil, {dir = 1})
  local fast = {}
  for i = 1, fast_rev + 1 do table.insert(fast, {k = 1, v = (i % 2 == 0) and -1 or 1, t = i * MS}) end
  add('fast.1', 'fast', 1, fast)
  return s
end

do
  local s = session.new(root, 'vehka before/10nF!')
  check('session created', s ~= nil)
  eq('label cleaned', s.label, 'vehka-before-10nF')
  s:add_events('kernel', 'cw.1', clean_turn(1, 2, 1))
  s:add_events('norns', 'cw.1', clean_turn(1, 2, 1))
  check('flush', s:flush())
  local before = summary_for('before', 3, 4, 39)
  before.meta.note = 'line1\n"quoted"'
  before.meta.ratio = 0.1
  check('save', s:save_summary(before))
  local loaded = session.load_summary(s.dir)
  check('load', loaded ~= nil)
  eq('roundtrip label', loaded.meta.label, 'before')
  eq('roundtrip string', loaded.meta.note, 'line1\n"quoted"')
  eq('roundtrip float', loaded.meta.ratio, 0.1)
  eq('roundtrip plus', loaded.phases['cw.1'].layers.kernel[1].plus, 39)
  eq('defaults filled', loaded.meta.bounce_ms, 10)
  eq('order kept', table.concat(loaded.order, ','), 'idle,cw.1,fast.1')
  local ev = session.load_events(s.dir)
  eq('events read back', #ev.kernel['cw.1'], 4)
  eq('event fields', ev.norns['cw.1'][2].t, 105 * MS)

  -- a summary from an older/partial format still loads
  os.execute('mkdir -p "' .. root .. 'old"')
  session.write_file(root .. 'old/summary.lua', 'return {meta = {label = "x"}}')
  local old = session.load_summary(root .. 'old/')
  eq('old loads', old.meta.label, 'x')
  eq('old has phases', type(old.phases), 'table')

  -- listing: only session dirs, newest first
  os.execute('mkdir -p "' .. root .. '991231-235959_z"')
  local list = session.list(root)
  eq('list newest first', list[1], '991231-235959_z')
  eq('list size', #list, 2)

  check('notes', session.write_notes(s.dir, 'soldered 10nF'))
  eq('notes read', session.read_notes(s.dir), 'soldered 10nF\n')
end

os.execute('rm -rf "' .. root .. '"')

-- ---------------------------------------------------------------- compare

do
  local a = session.upgrade(summary_for('before', 3, 4, 39))
  local b = session.upgrade(summary_for('after', 0, 0, 40))
  local rows = compare.rows(a, b)
  local by = {}
  for _, r in ipairs(rows) do by[r.knob .. r.id] = r end
  eq('idle a', by['1idle'].a, 3)
  eq('idle b', by['1idle'].b, 0)
  eq('idle better', by['1idle'].mark, '+')
  eq('fast rev a', by['1fast_rev'].a, 4)
  eq('fast rev better', by['1fast_rev'].mark, '+')
  eq('spd a', by['1spd'].a, 39 / 20)
  eq('spd better', by['1spd'].mark, '+')
  eq('spd fmt', compare.fmt(by['1spd'].a, by['1spd']), '1.95')
  eq('drop equal', by['1drop'].mark, '=')
  local worse = compare.rows(b, a)
  for _, r in ipairs(worse) do
    if r.knob == 1 and r.id == 'idle' then eq('idle worse', r.mark, '-') end
  end
end

print(string.format('%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
