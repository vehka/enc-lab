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

local function has(lines, pat)
  for _, l in ipairs(lines) do if l:find(pat) then return l end end
  return nil
end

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
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, turns = 1})
  eq('steps per turn', d[2].steps_per_turn, 40.0)
  eq('cw has no reference', d[2].error, nil)
  local v = metrics.verdict('count', 2, m, d)
  eq('clean verdict', v.level, 'ok')
  check('clean verdict text', v.lines[1]:find('E2: 40 steps/turn, 0 rev %- OK'), v.lines[1])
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
  eq('bounce clicks', m[1].clicks, 2)
  eq('bounce clean', m[1].clean, 1)
  eq('bounce worst', m[1].worst, 3)
  local v = metrics.verdict('fast', 1, m, {})
  eq('bounce verdict', v.level, 'fail')
  check('bounce word', v.lines[1]:find('50%% clean clicks %- BOUNCE'), v.lines[1])
end

do -- clicks: bursts separated by >= 2 ms of quiet; chatter inside one burst
  local ev = {}
  local t = 0
  for i = 1, 100 do
    t = t + 12 * MS
    table.insert(ev, {k = 2, v = 1, t = t})
    if i % 10 == 0 then -- every tenth click chatters: + - + - + within 0.2 ms
      for j = 1, 4 do table.insert(ev, {k = 2, v = (j % 2 == 1) and -1 or 1, t = t + j * 50}) end
    end
  end
  local m = metrics.compute(ev, 10 * MS, 2)
  eq('clicks', m[2].clicks, 100)
  eq('clean', m[2].clean, 90)
  eq('clean ratio', metrics.clean_ratio(m[2]), 0.9)
  eq('events per click', metrics.events_per_click(m[2]), 1.4)
  eq('worst', m[2].worst, 5)
  eq('bad net', m[2].bad_net, 0) -- + - + - + nets to +1: chatter, but counted right
  eq('silent knob no clicks', metrics.clean_ratio(m[1]), nil)
  local v = metrics.verdict('fast', 2, m, {})
  eq('90% clean is chatter (warn)', v.level, 'warn')
  check('ev/click line', v.lines[2]:find('100 clicks, 1.4 ev/click, worst 5'), v.lines[2])
  -- slow clean turn: every click clean
  local c = metrics.compute(clean_turn(1, 20, 1), 10 * MS, 1)
  -- this fixture has 2 steps 5 ms apart per detent: 5 ms of quiet makes them 2 clicks
  eq('clean turn clicks', c[1].clicks, 40)
  eq('clean turn all clean', metrics.clean_ratio(c[1]), 1.0)
end

do -- idle drift
  local m = metrics.compute({{k = 3, v = -1, t = 30000 * MS}}, 10 * MS, 4)
  local v = metrics.verdict('idle', nil, m, {})
  eq('drift verdict', v.level, 'fail')
  check('drift text', v.lines[1]:find('E3 1 %- DRIFT'), v.lines[1])
  local clean = metrics.verdict('idle', nil, metrics.compute({}, 10 * MS, 4), {})
  eq('idle clean', clean.level, 'ok')
end

do -- ccw against cw, and a wrong-direction step in a counted turn
  local ev = clean_turn(1, 20, -1)
  table.remove(ev, 7)
  local m = metrics.compute(ev, 10 * MS, 3)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = -1, turns = 1, expected = {40}})
  eq('ccw error', d[1].error, -1)
  local v = metrics.verdict('count', 1, m, d)
  eq('1 step off is lining up the mark', v.level, 'ok')
  check('ccw vs cw line', has(v.lines, '%-1 steps vs cw %(40%)'), table.concat(v.lines, '|'))
  for _ = 1, 4 do table.remove(ev, 1) end
  m = metrics.compute(ev, 10 * MS, 3)
  d = metrics.derive({kernel = m}, {kind = 'count', dir = -1, turns = 1, expected = {40}})
  v = metrics.verdict('count', 1, m, d)
  eq('5 off: mismatch', v.level, 'warn')
  check('mismatch word', v.lines[1]:find('MISMATCH'), v.lines[1])

  -- mid-motion wrong-direction step (5 ms after the last step): contact trouble
  local mid = clean_turn(1, 20, -1)
  table.insert(mid, 10, {k = 1, v = 1, t = mid[9].t + 2 * MS})
  table.insert(mid, 11, {k = 1, v = -1, t = mid[9].t + 4 * MS})
  m = metrics.compute(mid, 1 * MS, 3)
  d = metrics.derive({kernel = m}, {kind = 'count', dir = -1, turns = 1, expected = {40}})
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
  check('others text', has(v.lines, 'others: E4 %+1'), table.concat(v.lines, '|'))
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
  local d = metrics.derive({kernel = km, norns = nm}, {kind = 'slow', lat = lat})
  local v = metrics.verdict('slow', 1, km, d)
  eq('drop warn', v.level, 'warn')
  check('drop text', v.lines[#v.lines]:find('matron drop: E1 25%%'), v.lines[#v.lines])
  local fv = metrics.verdict('fast', 1, km, d)
  check('fast: filtered, not judged', has(fv.lines, 'matron filtered: E1 25%%'), table.concat(fv.lines, '|'))
  eq('fast drop no warn', fv.level, 'ok')
end

do -- a regrip halfway: pause, nudge back 1 step, then turn it forward again
  local ev = clean_turn(2, 10, 1)
  local t = ev[#ev].t + 400 * MS            -- hand lets go and regrips
  table.insert(ev, {k = 2, v = -1, t = t})  -- the new grip pulls it back a step
  t = t + 250 * MS
  table.insert(ev, {k = 2, v = 1, t = t})   -- turning again redoes that step
  for _, e in ipairs(clean_turn(2, 10, 1, t)) do table.insert(ev, e) end
  local m = metrics.compute(ev, 10 * MS, 4)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, turns = 1})
  eq('regrip wrong', d[2].wrong, 1)
  eq('regrip wrong ignored', d[2].wrong_regrip, 1)
  eq('regrip wrong other', d[2].wrong_other, 0)
  eq('regrip net exact', d[2].net, 40)
  eq('regrip steps per turn', d[2].steps_per_turn, 40.0)
  local v = metrics.verdict('count', 2, m, d)
  eq('regrip verdict ok', v.level, 'ok')
  check('regrip note', has(v.lines, '1 back at regrips'), table.concat(v.lines, '|'))
  eq('paused rev', m[2].paused_rev, 2)
  local sv = metrics.verdict('slow', 2, m, d)
  eq('slow ignores paused rev', sv.level, 'ok')
end

do -- a backwards nudge when first gripping counts as a regrip too
  local ev = {{k = 1, v = -1, t = 0}}
  for _, e in ipairs(clean_turn(1, 20, 1, 300 * MS)) do table.insert(ev, e) end
  table.insert(ev, {k = 1, v = 1, t = ev[#ev].t + 100 * MS})
  local m = metrics.compute(ev, 10 * MS, 1)
  local d = metrics.derive({kernel = m}, {kind = 'count', dir = 1, turns = 1})
  eq('start nudge ignored', d[1].wrong_other, 0)
  eq('start nudge net', d[1].net, 40)
  eq('start nudge verdict', metrics.verdict('count', 1, m, d).level, 'ok')
end

do -- fast count: judged against turns x the slow steps per turn
  local function spin(n, extra_wrong)
    local ev, t = {}, 0
    for _ = 1, n do t = t + 12 * MS; table.insert(ev, {k = 1, v = 1, t = t}) end
    for i = 1, extra_wrong or 0 do -- chatter: a wrong step and its redo, 100 us apart
      local base = ev[i * 5].t
      table.insert(ev, {k = 1, v = -1, t = base + 100}); table.insert(ev, {k = 1, v = 1, t = base + 200})
    end
    table.sort(ev, function(a, b) return a.t < b.t end)
    return metrics.compute(ev, 10 * MS, 1)
  end
  local function judge(m, expected)
    local d = metrics.derive({kernel = m}, {kind = 'fcount', dir = 1, turns = 2, expected = {expected}})
    return metrics.verdict('fcount', 1, m, d), d
  end
  local v, d = judge(spin(81), 80)
  eq('fcount within tolerance', v.level, 'ok')
  eq('fcount error', d[1].error, 1)
  check('fcount line', v.lines[1]:find('E1: 81 steps, 80 expected %- OK'), v.lines[1])
  check('fcount pct', has(v.lines, '%+1 steps %(%+1%%%), 2 turns'), table.concat(v.lines, '|'))
  eq('tolerance 80', metrics.fcount_tolerance(80), 4)
  eq('tolerance 20', metrics.fcount_tolerance(20), 2)
  v = judge(spin(177), 80)
  eq('fcount extra', v.level, 'fail')
  check('fcount extra word', v.lines[1]:find('EXTRA'), v.lines[1])
  v = judge(spin(70), 80)
  check('fcount missed word', v.lines[1]:find('MISSED'), v.lines[1])
  v = judge(spin(80, 3), 80)
  eq('fcount chatter but right count', v.level, 'warn')
  check('fcount chatter word', v.lines[1]:find('CHATTER'), v.lines[1])
  check('fcount wrong-dir line', has(v.lines, '3 wrong%-dir steps mid%-spin'), table.concat(v.lines, '|'))
  local m = spin(80)
  local nd = metrics.derive({kernel = m}, {kind = 'fcount', dir = 1, turns = 2})
  local nv = metrics.verdict('fcount', 1, m, nd)
  eq('fcount without reference', nv.level, 'warn')
  check('no reference word', nv.lines[1]:find('NO REFERENCE'), nv.lines[1])
end

-- ---------------------------------------------------------------- protocol

do
  local quick = protocol.steps('quick', 4)
  eq('quick steps', #quick, 1 + 4 * 4)
  eq('quick first', quick[1].tag, 'idle')
  eq('quick second', quick[2].tag, 'cw.1')
  local full = protocol.steps('full', 3)
  eq('full steps', #full, 1 + 3 * 6 + 1)
  local fc = quick[#quick]
  eq('fcount last in quick', fc.tag, 'fcount.4')
  eq('fcount turns', protocol.turns(fc.phase, 2), 2)
  eq('cw turns', protocol.turns(quick[2].phase, 2), 1)
  eq('fast has no turns', protocol.turns(protocol.by_id.fast, 2), nil)
  local fl = protocol.instruction(fc, 3)
  eq('fcount text', fl[1] .. '|' .. fl[2], 'spin E4 FAST clockwise|exactly 3 full turns')
  local lines = protocol.instruction(quick[2], 2)
  eq('instruction', lines[1] .. '|' .. lines[2], 'mark E1, turn it ONE|full turn clockwise, slowly')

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
  r:key(3); r:key(3); r:key(3) -- fcount
  eq('done', r.state, 'done'); check('done callback', done)
  eq('accepted all', table.concat(accepted, ','), 'idle,cw.1,ccw.1,fast.1,fcount.1')
end

-- ---------------------------------------------------------------- session

local tmp = os.getenv('TMPDIR') or '/tmp'
local root = tmp .. '/enclab-test-' .. os.time() .. '-' .. math.random(1e6) .. '/'
os.execute('mkdir -p "' .. root .. '"')

-- a summary: idle drift, a slow cw turn of spd_steps, a fast
-- spin of 10 clicks of which `bouncy` chatter, a fast count off by fc_err
local function summary_for(label, idle_steps, bouncy, spd_steps, fc_err)
  local s = {
    meta = {format = session.FORMAT, label = label, n_knobs = 2, helper = true, fcount_turns = 2,
      status = 'complete'},
    phases = {}, order = {},
  }
  local function add(tag, id, knob, kernel_ev, norns_ev, opts)
    local km = metrics.compute(kernel_ev, 10 * MS, 2)
    local nm = metrics.compute(norns_ev or kernel_ev, 10 * MS, 2)
    opts = opts or {}
    opts.kind = protocol.by_id[id].kind
    opts.dir = protocol.by_id[id].dir
    opts.turns = protocol.turns(protocol.by_id[id], 2)
    local derived = metrics.derive({kernel = km, norns = nm}, opts)
    s.phases[tag] = {id = id, knob = knob, layers = {kernel = km, norns = nm},
      derived = derived, duration_s = 2,
      verdict = metrics.verdict(opts.kind, knob, km, derived)}
    table.insert(s.order, tag)
  end
  local idle = {}
  for i = 1, idle_steps do table.insert(idle, {k = 1, v = 1, t = i * 1000 * MS}) end
  add('idle', 'idle', nil, idle)
  local cw = {}
  for i = 1, spd_steps do table.insert(cw, {k = 1, v = 1, t = i * 100 * MS}) end
  add('cw.1', 'cw', 1, cw)
  local fast = {}
  for i = 1, 10 do
    local t = i * 20 * MS
    table.insert(fast, {k = 1, v = 1, t = t})
    if i <= bouncy then
      table.insert(fast, {k = 1, v = -1, t = t + 50})
      table.insert(fast, {k = 1, v = 1, t = t + 100})
    end
  end
  add('fast.1', 'fast', 1, fast, {{k = 1, v = 1, t = 0}})
  local fc = {}
  for i = 1, 40 + fc_err do table.insert(fc, {k = 1, v = 1, t = i * 10 * MS}) end
  add('fcount.1', 'fcount', 1, fc, nil, {expected = {40}})
  return s
end

do
  local s = session.new(root, 'vehka before/10nF!')
  check('session created', s ~= nil)
  eq('label cleaned', s.label, 'vehka-before-10nF')
  s:add_events('kernel', 'cw.1', clean_turn(1, 2, 1))
  s:add_events('norns', 'cw.1', clean_turn(1, 2, 1))
  check('flush', s:flush())
  local before = summary_for('before', 3, 4, 19, 3)
  before.meta.note = 'line1\n"quoted"'
  before.meta.ratio = 0.1
  check('save', s:save_summary(before))
  local loaded = session.load_summary(s.dir)
  check('load', loaded ~= nil)
  eq('roundtrip label', loaded.meta.label, 'before')
  eq('roundtrip string', loaded.meta.note, 'line1\n"quoted"')
  eq('roundtrip float', loaded.meta.ratio, 0.1)
  eq('roundtrip plus', loaded.phases['cw.1'].layers.kernel[1].plus, 19)
  eq('defaults filled', loaded.meta.bounce_ms, 10)
  eq('order kept', table.concat(loaded.order, ','), 'idle,cw.1,fast.1,fcount.1')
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

  -- format 1 (no click metrics): recomputed from events.csv on load
  local s1 = session.new(root, 'old-format', os.time() - 3600)
  local fast = {}
  for i = 1, 4 do
    table.insert(fast, {k = 1, v = 1, t = i * 20 * MS})
    if i == 1 then table.insert(fast, {k = 1, v = -1, t = 20 * MS + 40}) end
  end
  s1:add_events('kernel', 'fast.1', fast)
  s1:flush()
  s1:save_summary({
    meta = {format = 1, label = 'old', n_knobs = 2, helper = true, bounce_ms = 10},
    phases = {['fast.1'] = {id = 'fast', kind = 'fast', knob = 1,
      layers = {kernel = {{plus = 4, minus = 1, net = 3, events = 5, rev = 1, fast_rev = 1}}},
      derived = {{}}, verdict = {level = 'fail', lines = {'old text'}}}},
    order = {'fast.1'},
  })
  local up = session.load_summary(s1.dir)
  eq('migrated format', up.meta.format, session.FORMAT)
  eq('migrated clicks', up.phases['fast.1'].layers.kernel[1].clicks, 4)
  eq('migrated clean', up.phases['fast.1'].layers.kernel[1].clean, 3)
  check('migrated verdict', up.phases['fast.1'].verdict.lines[1]:find('75%% clean clicks'),
    up.phases['fast.1'].verdict.lines[1])
  check('migration noted', up.meta.migrated)

  check('notes', session.write_notes(s.dir, 'soldered 10nF'))
  eq('notes read', session.read_notes(s.dir), 'soldered 10nF\n')
end

os.execute('rm -rf "' .. root .. '"')

-- ---------------------------------------------------------------- compare

do
  local a = session.upgrade(summary_for('before', 3, 4, 19, 3))
  local b = session.upgrade(summary_for('after', 0, 0, 20, 0))
  local rows = compare.rows(a, b)
  local by = {}
  for _, r in ipairs(rows) do by[r.knob .. r.id] = r end
  eq('clean a', by['1clean'].a, 60.0)
  eq('clean b', by['1clean'].b, 100.0)
  eq('clean better (higher)', by['1clean'].mark, '+')
  eq('clean fmt', compare.fmt(by['1clean'].a, by['1clean']), '60')
  eq('clean delta fmt', compare.fmt(by['1clean'].delta, by['1clean'], true), '+40')
  eq('ev/click a', by['1epc'].a, 1.8)
  eq('ev/click fmt', compare.fmt(by['1epc'].a, by['1epc']), '1.8')
  eq('worst a', by['1worst'].a, 3)
  eq('clicks info only', by['1clicks'].mark, '')
  eq('fcount err a', by['1fcount'].a, 3)
  eq('fcount err fmt', compare.fmt(by['1fcount'].a, by['1fcount']), '+3')
  eq('fcount better', by['1fcount'].mark, '+')
  eq('idle a', by['1idle'].a, 3)
  eq('idle better', by['1idle'].mark, '+')
  eq('steps per turn a', by['1spt'].a, 19.0)
  eq('steps per turn info only', by['1spt'].mark, '')
  eq('steps per turn fmt', compare.fmt(by['1spt'].a, by['1spt']), '19.0')
  eq('no st/det in new sessions', by['1spd'], nil)
  eq('lua rate', by['1lua_rate'].a, 0.5)
  local worse = compare.rows(b, a)
  for _, r in ipairs(worse) do
    if r.knob == 1 and r.id == 'clean' then eq('clean worse', r.mark, '-') end
  end

  local t = compare.table(a)
  eq('table knobs', t.n_knobs, 2)
  eq('table first row', t.rows[1].id, 'clean')
  eq('table value', t.rows[1].values[1], 60.0)
  eq('table silent knob', t.rows[1].values[2], nil)

  local lines = metrics.describe(a.phases['fast.1'], 2)
  check('describe verdict', lines[1]:find('E1: 60%% clean clicks %- BOUNCE'), lines[1])
  check('describe clicks', has(lines, '10 clicks, 60%% clean'), table.concat(lines, '|'))
  check('describe lua', has(lines, 'Lua: 1 ev'), table.concat(lines, '|'))
  local idle_lines = metrics.describe(a.phases['idle'], 2)
  check('describe idle lists moving knobs only', has(idle_lines, 'E1 kernel') and not has(idle_lines, 'E2 kernel'),
    table.concat(idle_lines, '|'))
  local fl = metrics.describe(a.phases['fcount.1'], 2)
  check('describe fcount', has(fl, 'E1: 43 steps, 40 expected %- EXTRA'), table.concat(fl, '|'))
end

print(string.format('%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)
