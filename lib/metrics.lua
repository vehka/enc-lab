-- enc-lab metrics: pure functions, events -> per-knob metrics and verdicts.
-- No norns globals: runs under plain lua5.3 (tests/run.lua).
--
-- An event is {k = knob, v = value (+/-n steps), t = microseconds}.
-- Event lists are in time order.

local M = {}

-- Verdict thresholds, in one place so they can be tuned after real data.
-- A metric strictly greater than its limit fails/warns.
M.thresholds = {
  idle_steps = 0,      -- any step with hands off = drift
  touch_steps = 0,     -- steps while resting a finger without turning
  count_error = 2,     -- ccw vs cw full turn: |difference| in steps (lining up the mark)
  fcount_error_min = 2,      -- fast count: allowed |error| in steps ...
  fcount_error_ratio = 0.05, -- ... or this share of the expected steps, if larger
  count_wrong = 0,     -- wrong-direction steps in a counted turn
  slow_rev = 0,        -- reversals while turning slowly one way
  fast_rev = 0,        -- reversals faster than bounce_ms
  tap_steps = 0,       -- steps from tapping the case
  other_steps = 0,     -- steps on knobs that should be untouched
  drop_warn = 0.05,    -- matron dropped > 5% of kernel steps
  -- a reversal after at least this long without steps starts a "regrip" run:
  -- a hand changing grip (about every half turn) often nudges the knob back.
  -- Those steps are reported but don't fail a counted turn.
  pause_ms = 150,
  -- real steps: one contact transition of the encoder. Its events (the
  -- step plus any contact chatter) come in a burst; a quiet gap of at least
  -- click_gap_ms separates two steps. A clean step is exactly one event.
  -- (Stored under the field names clicks/clean/worst for compatibility.)
  click_gap_ms = 2,
  clean_fail = 0.90,   -- fast spin: fewer than 90% clean steps = BOUNCE
  clean_warn = 0.99,   -- fewer than 99% = warn
}

-- gap histogram bucket upper bounds, milliseconds (last bucket is open)
M.gap_buckets_ms = {1, 3, 10, 30, 100}
M.gap_labels = {'<1', '1-3', '3-10', '10-30', '30-100', '>100'}

local function new_knob()
  local hist = {}
  for i = 1, #M.gap_buckets_ms + 1 do hist[i] = 0 end
  return {
    plus = 0, minus = 0, net = 0, events = 0,
    rev = 0, fast_rev = 0, paused_rev = 0, min_gap_us = nil, hist = hist,
    -- steps in runs that began after a pause (or at the phase start), by direction
    regrip_plus = 0, regrip_minus = 0,
    -- clicks (bursts): count, clean = exactly one event, bad_net = |net| ~= 1,
    -- worst = most events in one click
    clicks = 0, clean = 0, bad_net = 0, worst = 0,
    first_t = nil, last_t = nil,
  }
end

local function bucket(gap_us)
  local ms = gap_us / 1000
  for i, b in ipairs(M.gap_buckets_ms) do
    if ms < b then return i end
  end
  return #M.gap_buckets_ms + 1
end

--- Metrics for one layer's event list.
-- @param events list of {k, v, t}
-- @param bounce_us reversal gap below which a reversal counts as fast
-- @param n_knobs knobs to report even if silent
-- @param pause_us gap that makes the next run a regrip (default from thresholds)
-- @return table knob -> metrics
function M.compute(events, bounce_us, n_knobs, pause_us, click_gap_us)
  pause_us = pause_us or M.thresholds.pause_ms * 1000
  click_gap_us = click_gap_us or M.thresholds.click_gap_ms * 1000
  local out = {}
  local last_dir = {}
  local regrip = {} -- knob -> current run started after a pause
  local burst = {}  -- knob -> {n = events, net = steps} of the current click
  local function close_click(m, b)
    m.clicks = m.clicks + 1
    if b.n == 1 then m.clean = m.clean + 1 end
    if math.abs(b.net) ~= 1 then m.bad_net = m.bad_net + 1 end
    if b.n > m.worst then m.worst = b.n end
  end
  for k = 1, (n_knobs or 0) do out[k] = new_knob() end
  for _, e in ipairs(events) do
    local m = out[e.k]
    if not m then m = new_knob(); out[e.k] = m end
    local d = e.v > 0 and 1 or -1
    if m.last_t == nil then
      regrip[e.k] = true -- the first run of a phase starts from rest
    else
      local gap = e.t - m.last_t
      if m.min_gap_us == nil or gap < m.min_gap_us then m.min_gap_us = gap end
      local b = bucket(gap)
      m.hist[b] = m.hist[b] + 1
      if gap >= click_gap_us then
        close_click(m, burst[e.k])
        burst[e.k] = nil
      end
      if last_dir[e.k] ~= d then
        m.rev = m.rev + 1
        if gap < bounce_us then m.fast_rev = m.fast_rev + 1 end
        if gap >= pause_us then m.paused_rev = m.paused_rev + 1 end
        regrip[e.k] = gap >= pause_us
      end
    end
    if d > 0 then m.plus = m.plus + e.v else m.minus = m.minus - e.v end
    if regrip[e.k] then
      if d > 0 then m.regrip_plus = m.regrip_plus + e.v
      else m.regrip_minus = m.regrip_minus - e.v end
    end
    m.events = m.events + 1
    local b = burst[e.k]
    if not b then b = {n = 0, net = 0}; burst[e.k] = b end
    b.n = b.n + 1
    b.net = b.net + e.v
    m.first_t = m.first_t or e.t
    m.last_t = e.t
    last_dir[e.k] = d
  end
  for k, m in pairs(out) do
    m.net = m.plus - m.minus
    if burst[k] then close_click(m, burst[k]) end
  end
  return out
end

--- Share of real steps (bursts) that produced exactly one event (nil without any).
function M.clean_ratio(m)
  if not m or (m.clicks or 0) == 0 then return nil end
  return m.clean / m.clicks
end

--- Events per real step (nil without any).
function M.events_per_click(m)
  if not m or (m.clicks or 0) == 0 then return nil end
  return m.events / m.clicks
end

function M.steps(m)
  if not m then return 0 end
  return m.plus + m.minus
end

local function percentile(sorted, p)
  if #sorted == 0 then return nil end
  local i = math.max(1, math.min(#sorted, math.ceil(p * #sorted)))
  return sorted[i]
end

--- Pair norns-layer events with the kernel events that caused them.
-- Each norns event is matched to the latest unmatched kernel event on the
-- same knob, in the same direction, at most max_us earlier.
-- @return table knob -> {p50 = us, p95 = us, n = matched}
function M.latency(kernel, norns, max_us)
  max_us = max_us or 200000
  local by_knob = {}
  for _, e in ipairs(kernel) do
    by_knob[e.k] = by_knob[e.k] or {}
    table.insert(by_knob[e.k], e)
  end
  local lat = {}
  local cursor = {}
  for _, n in ipairs(norns) do
    local ks = by_knob[n.k]
    if ks then
      local i = cursor[n.k] or 1
      -- advance past kernel events that happened before this norns event
      local best = nil
      while i <= #ks and ks[i].t <= n.t do
        if (ks[i].v > 0) == (n.v > 0) then best = i end
        i = i + 1
      end
      cursor[n.k] = i
      if best and n.t - ks[best].t <= max_us then
        lat[n.k] = lat[n.k] or {}
        table.insert(lat[n.k], n.t - ks[best].t)
      end
    end
  end
  local out = {}
  for k, l in pairs(lat) do
    table.sort(l)
    out[k] = {p50 = percentile(l, 0.5), p95 = percentile(l, 0.95), n = #l}
  end
  return out
end

--- Fraction of kernel steps that never reached Lua (0 when nothing to drop).
function M.drop_rate(km, nm)
  local ks = M.steps(km)
  if ks == 0 then return nil end
  local r = (ks - M.steps(nm)) / ks
  if r < 0 then r = 0 end
  return r
end

--- Derived per-knob numbers for one phase.
-- @param layers {kernel = knob->metrics or nil, norns = knob->metrics}
-- @param opts {kind = phase kind, dir = +1/-1,
--   lat = latency table, turns = full turns asked for (counted phases),
--   expected = knob -> expected net steps (optional)}
function M.derive(layers, opts)
  local out = {}
  local ref = layers.kernel or layers.norns or {}
  for k, m in pairs(ref) do
    local d = {}
    if layers.kernel and layers.norns then
      d.drop_rate = M.drop_rate(layers.kernel[k], layers.norns[k])
    end
    if (opts.kind == 'count' or opts.kind == 'fcount') and opts.turns then
      local wrong = opts.dir > 0 and m.minus or m.plus
      local wrong_regrip = opts.dir > 0 and (m.regrip_minus or 0) or (m.regrip_plus or 0)
      -- net movement in the asked direction: a regrip backtrack that is
      -- turned forward again cancels out
      local net = m.net * opts.dir
      d.net = net
      d.turns = opts.turns
      d.steps_per_turn = net / opts.turns
      d.wrong = wrong                      -- all wrong-direction steps
      d.wrong_regrip = wrong_regrip        -- of those, after a pause
      d.wrong_other = wrong - wrong_regrip -- mid-motion: contact trouble
      -- expected steps come from an earlier phase (ccw: the cw turn; fast
      -- count: the slow turns), not from an assumed steps per turn
      local expected = opts.expected and opts.expected[k]
      if expected then
        d.expected = expected
        d.error = net - expected
      end
    end
    if opts.lat and opts.lat[k] then
      d.lat_p50 = opts.lat[k].p50
      d.lat_p95 = opts.lat[k].p95
    end
    out[k] = d
  end
  return out
end

local function fmt_num(x)
  if x == nil then return '-' end
  if math.abs(x - math.floor(x + 0.5)) < 0.005 then
    return string.format('%d', math.floor(x + 0.5))
  end
  return string.format('%.2f', x)
end
M.fmt_spd = fmt_num -- older name
M.fmt_num = fmt_num

--- Allowed |error| for a fast count expecting `expected` steps.
function M.fcount_tolerance(expected, th)
  th = th or M.thresholds
  return math.max(th.fcount_error_min, math.floor(th.fcount_error_ratio * math.abs(expected) + 0.5))
end

--- One-screen verdict for a phase.
-- @param kind phase kind: idle, touch, count, slow, fast, tap
-- @param target target knob, or nil for all-knob phases
-- @param m knob -> metrics (the measured layer)
-- @param derived knob -> derived numbers
-- @return {level = 'ok'|'warn'|'fail', lines = {...}}
function M.verdict(kind, target, m, derived, th)
  th = th or M.thresholds
  local lines = {}
  local level = 'ok'
  local function raise(l)
    if l == 'fail' or (l == 'warn' and level == 'ok') then level = l end
  end
  local knobs = {}
  for k in pairs(m) do table.insert(knobs, k) end
  table.sort(knobs)

  if kind == 'idle' or kind == 'tap' or (kind == 'touch' and not target) then
    local limit = th[kind .. '_steps']
    local bad = {}
    for _, k in ipairs(knobs) do
      local s = M.steps(m[k])
      if s > limit then table.insert(bad, string.format('E%d %d', k, s)) end
    end
    if #bad == 0 then
      table.insert(lines, 'no steps - OK')
    else
      raise('fail')
      local word = kind == 'tap' and 'CHATTER' or 'DRIFT'
      table.insert(lines, table.concat(bad, ', ') .. ' - ' .. word)
    end
  else
    local t = m[target] or {plus = 0, minus = 0, rev = 0, fast_rev = 0}
    local d = derived[target] or {}
    local s = M.steps(t)
    if kind == 'touch' then
      if s > th.touch_steps then
        raise('fail')
        table.insert(lines, string.format('E%d: %d steps - DRIFT', target, s))
      else
        table.insert(lines, string.format('E%d: no steps - OK', target))
      end
    elseif kind == 'count' then
      local word = 'OK'
      if s == 0 then
        word = 'NO STEPS'; raise('fail')
      elseif (d.wrong_other or 0) > th.count_wrong then
        word = 'WRONG DIR'; raise('fail')
      elseif d.error and math.abs(d.error) > th.count_error then
        word = 'MISMATCH'; raise('warn')
      end
      table.insert(lines, string.format('E%d: %s steps/turn, %d rev - %s',
        target, fmt_num(d.steps_per_turn or d.net), t.rev, word))
      if d.error and d.error ~= 0 then
        table.insert(lines, string.format('%+d steps vs cw (%d)', d.error, d.expected))
      end
      if (d.wrong_other or 0) > 0 then
        table.insert(lines, string.format('%d wrong-dir mid-turn', d.wrong_other))
      end
      if (d.wrong_regrip or 0) > 0 then
        table.insert(lines, string.format('%d back at regrips (ignored)', d.wrong_regrip))
      end
      local cr = M.clean_ratio(t)
      if cr then
        table.insert(lines, string.format('%d steps, %d%% clean, worst %d ev',
          t.clicks, math.floor(cr * 100 + 0.5), t.worst))
      end
    elseif kind == 'fcount' then
      -- the count at speed: the miscount is the result; wrong-direction
      -- steps at speed are a symptom of bounce, reported below
      local word = 'OK'
      if s == 0 then
        word = 'NO STEPS'; raise('fail')
      elseif not d.expected then
        word = 'NO REFERENCE'; raise('warn')
      elseif math.abs(d.error) > M.fcount_tolerance(d.expected, th) then
        word = d.error < 0 and 'MISSED' or 'EXTRA'; raise('fail')
      elseif (d.wrong_other or 0) > th.count_wrong then
        word = 'CHATTER'; raise('warn')
      end
      if d.expected then
        table.insert(lines, string.format('E%d: net %d, %d expected - %s',
          target, d.net or 0, d.expected, word))
        local pct = d.expected ~= 0 and string.format(' (%+d%%)',
          math.floor(d.error / d.expected * 100 + 0.5)) or ''
        table.insert(lines, string.format('%+d steps%s, %s turns', d.error, pct, fmt_num(d.turns)))
      else
        table.insert(lines, string.format('E%d: net %d - %s', target, d.net or 0, word))
        table.insert(lines, 'no slow turn of E' .. target .. ' to compare')
      end
      if (d.wrong_other or 0) > 0 then
        table.insert(lines, string.format('%d wrong-dir steps mid-spin', d.wrong_other))
      end
      local cr = M.clean_ratio(t)
      if cr then
        table.insert(lines, string.format('%d steps, %d%% clean, worst %d ev',
          t.clicks, math.floor(cr * 100 + 0.5), t.worst))
      end
    elseif kind == 'slow' then
      local word = 'OK'
      -- reversals after a pause are the hand, not the encoder
      local rev = t.rev - (t.paused_rev or 0)
      if t.fast_rev > th.fast_rev then word = 'BOUNCE'; raise('fail')
      elseif rev > th.slow_rev then word = 'REV'; raise('warn') end
      table.insert(lines, string.format('E%d: %d steps, %d rev, %d fast - %s',
        target, s, rev, t.fast_rev, word))
    elseif kind == 'fast' then
      local word = 'OK'
      local cr = M.clean_ratio(t)
      if not cr then word = 'NO STEPS'; raise('fail')
      elseif cr < th.clean_fail then word = 'BOUNCE'; raise('fail')
      elseif cr < th.clean_warn or t.fast_rev > th.fast_rev then word = 'CHATTER'; raise('warn') end
      table.insert(lines, string.format('E%d: %s%% clean steps - %s', target,
        cr and tostring(math.floor(cr * 100 + 0.5)) or '-', word))
      if cr then
        table.insert(lines, string.format('%d steps, %.1f ev/step, worst %d',
          t.clicks, M.events_per_click(t), t.worst))
      end
      local mg = '-'
      if t.min_gap_us then
        mg = t.min_gap_us < 1000 and string.format('%dus', t.min_gap_us)
          or string.format('%.1fms', t.min_gap_us / 1000)
      end
      table.insert(lines, string.format('%d fast rev, min gap %s', t.fast_rev, mg))
    end
    -- the knobs nobody should have touched
    local others = {}
    for _, k in ipairs(knobs) do
      if k ~= target and M.steps(m[k]) > th.other_steps then
        table.insert(others, string.format('E%d %+d', k, m[k].net))
      end
    end
    if #others > 0 then
      raise('warn')
      table.insert(lines, 'others: ' .. table.concat(others, ' '))
    end
  end

  -- matron drops. During chatter matron's filter eats most of the extra
  -- events, so in the fast spin it is reported, not judged.
  local drops = {}
  for _, k in ipairs(knobs) do
    local r = derived[k] and derived[k].drop_rate
    if r and (r > th.drop_warn or (kind == 'fast' and r > 0)) then
      table.insert(drops, string.format('E%d %d%%', k, math.floor(r * 100 + 0.5)))
    end
  end
  if #drops > 0 then
    if kind == 'fast' then
      table.insert(lines, 'matron filtered: ' .. table.concat(drops, ' '))
    else
      raise('warn')
      table.insert(lines, 'matron drop: ' .. table.concat(drops, ' '))
    end
  end
  return {level = level, lines = lines}
end

local function fmt_gap(us)
  if not us then return '-' end
  if us < 1000 then return string.format('%dus', us) end
  return string.format('%.1fms', us / 1000)
end
M.fmt_gap = fmt_gap

--- Text lines for one phase's detail page: the whole verdict, then the
-- numbers per encoder (the target only, or every knob that moved).
-- @param p a phase from a summary
-- @param n_knobs encoders in the session
function M.describe(p, n_knobs)
  local lines = {}
  local v = p.verdict or {}
  for _, l in ipairs(v.lines or {}) do table.insert(lines, l) end
  if p.duration_s then
    table.insert(lines, string.format('time %.1f s', p.duration_s))
  end
  local layers = p.layers or {}
  local measured = layers.kernel and 'kernel' or 'norns'
  local knobs = {}
  if p.knob then
    knobs = {p.knob}
  else
    for k = 1, n_knobs or 0 do
      local m = layers[measured] and layers[measured][k]
      if m and m.events > 0 then table.insert(knobs, k) end
    end
  end
  for _, k in ipairs(knobs) do
    local m = layers[measured] and layers[measured][k]
    local d = p.derived and p.derived[k] or {}
    table.insert(lines, string.format('-- E%d %s --', k, measured))
    if m then
      table.insert(lines, string.format('+%d -%d net %+d, %d ev', m.plus, m.minus, m.net, m.events))
      table.insert(lines, string.format('rev %d: %d fast, %d paused', m.rev, m.fast_rev, m.paused_rev or 0))
      table.insert(lines, 'min gap ' .. fmt_gap(m.min_gap_us))
      if (m.clicks or 0) > 0 then
        table.insert(lines, string.format('%d real steps, %d%% clean', m.clicks,
          math.floor(M.clean_ratio(m) * 100 + 0.5)))
        table.insert(lines, string.format('%.1f ev/step, worst %d', M.events_per_click(m), m.worst))
        table.insert(lines, string.format('steps net~=1: %d', m.bad_net or 0))
      end
      if m.hist then
        local h = {}
        for i, c in ipairs(m.hist) do
          if c > 0 then table.insert(h, M.gap_labels[i] .. ':' .. c) end
        end
        if #h > 0 then table.insert(lines, 'gaps ms ' .. table.concat(h, ' ')) end
      end
    end
    if d.steps_per_turn then
      table.insert(lines, string.format('%s steps/turn over %s turn(s)', fmt_num(d.steps_per_turn), fmt_num(d.turns)))
    end
    if d.expected then
      table.insert(lines, string.format('expected %d, error %+d', d.expected, d.error))
    end
    if d.steps_per_detent then -- older sessions
      table.insert(lines, string.format('%s/detent, err %+d', fmt_num(d.steps_per_detent), d.error or 0))
    end
    local nm = layers.norns and layers.norns[k]
    if layers.kernel and nm then
      local dur = p.duration_s and p.duration_s > 0 and p.duration_s or nil
      table.insert(lines, string.format('Lua: %d ev%s', nm.events,
        dur and string.format(', %.0f/s', nm.events / dur) or ''))
      if d.drop_rate then
        table.insert(lines, string.format('matron drop %d%%', math.floor(d.drop_rate * 100 + 0.5)))
      end
    end
    if d.lat_p50 then
      table.insert(lines, string.format('latency %dus, p95 %dus', d.lat_p50, d.lat_p95 or 0))
    end
  end
  return lines
end

return M
