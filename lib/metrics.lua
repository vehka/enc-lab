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
  count_error = 0,     -- |missed or extra steps| in a counted turn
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
function M.compute(events, bounce_us, n_knobs, pause_us)
  pause_us = pause_us or M.thresholds.pause_ms * 1000
  local out = {}
  local last_dir = {}
  local regrip = {} -- knob -> current run started after a pause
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
    m.first_t = m.first_t or e.t
    m.last_t = e.t
    last_dir[e.k] = d
  end
  for _, m in pairs(out) do m.net = m.plus - m.minus end
  return out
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
-- @param opts {detents = D, kind = phase kind, dir = +1/-1, lat = latency table}
function M.derive(layers, opts)
  local out = {}
  local ref = layers.kernel or layers.norns or {}
  for k, m in pairs(ref) do
    local d = {}
    if layers.kernel and layers.norns then
      d.drop_rate = M.drop_rate(layers.kernel[k], layers.norns[k])
    end
    if opts.kind == 'count' and opts.detents and opts.detents > 0 then
      local wrong = opts.dir > 0 and m.minus or m.plus
      local wrong_regrip = opts.dir > 0 and (m.regrip_minus or 0) or (m.regrip_plus or 0)
      -- net movement in the asked direction: a regrip backtrack that is
      -- turned forward again cancels out
      local net = m.net * opts.dir
      d.net = net
      d.steps_per_detent = net / opts.detents
      d.wrong = wrong                      -- all wrong-direction steps
      d.wrong_regrip = wrong_regrip        -- of those, after a pause
      d.wrong_other = wrong - wrong_regrip -- mid-motion: contact trouble
      local nominal = math.floor(d.steps_per_detent + 0.5)
      if nominal < 1 then nominal = 1 end
      d.nominal = nominal
      d.error = net - nominal * opts.detents
    end
    if opts.lat and opts.lat[k] then
      d.lat_p50 = opts.lat[k].p50
      d.lat_p95 = opts.lat[k].p95
    end
    out[k] = d
  end
  return out
end

local function fmt_spd(x)
  if x == nil then return '-' end
  if math.abs(x - math.floor(x + 0.5)) < 0.005 then
    return string.format('%d', math.floor(x + 0.5))
  end
  return string.format('%.2f', x)
end
M.fmt_spd = fmt_spd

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
      elseif math.abs(d.error or 0) > th.count_error then
        word = (d.error or 0) < 0 and 'MISSED' or 'EXTRA'; raise('warn')
      end
      table.insert(lines, string.format('E%d: %d net, %s/detent, %d rev - %s',
        target, d.net or 0, fmt_spd(d.steps_per_detent), t.rev, word))
      if (d.error or 0) ~= 0 then
        table.insert(lines, string.format('%+d vs %d/detent', d.error, d.nominal or 0))
      end
      if (d.wrong_other or 0) > 0 then
        table.insert(lines, string.format('%d wrong-dir mid-turn', d.wrong_other))
      end
      if (d.wrong_regrip or 0) > 0 then
        table.insert(lines, string.format('%d back at regrips (ignored)', d.wrong_regrip))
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
      if t.fast_rev > th.fast_rev then word = 'BOUNCE'; raise('fail') end
      local mg = t.min_gap_us and string.format('%.1fms', t.min_gap_us / 1000) or '-'
      table.insert(lines, string.format('E%d: %d fast rev, min gap %s - %s',
        target, t.fast_rev, mg, word))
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

  -- matron drops, any phase
  local drops = {}
  for _, k in ipairs(knobs) do
    local r = derived[k] and derived[k].drop_rate
    if r and r > th.drop_warn then
      table.insert(drops, string.format('E%d %d%%', k, math.floor(r * 100 + 0.5)))
    end
  end
  if #drops > 0 then
    raise('warn')
    table.insert(lines, 'matron drop: ' .. table.concat(drops, ' '))
  end
  return {level = level, lines = lines}
end

return M
