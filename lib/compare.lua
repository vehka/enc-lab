-- enc-lab compare: per-encoder key metrics of a session summary, as a table
-- for one session and as rows comparing two. No norns globals.
-- tools/compare.py mirrors these definitions: keep them in step.

local metrics = include and include('lib/metrics') or require('lib.metrics')

local M = {}

local function layer_of(s)
  return s.meta.helper and 'kernel' or 'norns'
end

local function knob_m(p, layer, k)
  local l = p and p.layers and p.layers[layer]
  return l and l[k]
end

-- the phases of one id (and knob, for per-knob phases)
local function phases(s, id, k)
  local out = {}
  for _, tag in ipairs(s.order) do
    local p = s.phases[tag]
    if p and p.id == id and (p.knob == nil or p.knob == k) then table.insert(out, p) end
  end
  return out
end

-- sum get(p) over the phases; nil if none had a value
local function sum(list, get)
  local total, seen = 0, false
  for _, p in ipairs(list) do
    local v = get(p)
    if v then total = total + v; seen = true end
  end
  return seen and total or nil
end

-- merged click counts over the phases of one id (kernel layer only:
-- the norns layer's timestamps are Lua dispatch times, not the contacts)
local function clicks(s, id, k)
  if not s.meta.helper then return nil end
  local c = {clicks = 0, clean = 0, events = 0, worst = 0}
  for _, p in ipairs(phases(s, id, k)) do
    local m = knob_m(p, 'kernel', k)
    if m and m.clicks then
      c.clicks = c.clicks + m.clicks
      c.clean = c.clean + m.clean
      c.events = c.events + m.events
      if m.worst > c.worst then c.worst = m.worst end
    end
  end
  if c.clicks == 0 then return nil end
  return c
end

local function counted(s, k)
  local list = phases(s, 'cw', k)
  for _, p in ipairs(phases(s, 'ccw', k)) do table.insert(list, p) end
  return list
end

local function derived_sum(list, k, field)
  return sum(list, function(p)
    local d = p.derived and p.derived[k]
    return d and d[field]
  end)
end

local function layer_sum(s, id, k, get)
  return sum(phases(s, id, k), function(p)
    local m = knob_m(p, layer_of(s), k)
    return m and get(m)
  end)
end

-- kind: 'higher' (higher is better), 'closeness' (closer to a whole number),
-- 'zero' (closer to 0); default lower is better. info: not a score.
M.metrics = {
  {id = 'clean', label = 'clean %', kind = 'higher', fmt = '%.0f',
    help = 'fast spin: clicks that gave exactly one event',
    get = function(s, k)
      local c = clicks(s, 'fast', k)
      return c and c.clean / c.clicks * 100
    end},
  {id = 'epc', label = 'ev/click', fmt = '%.1f',
    help = 'fast spin: kernel events per click (1 is perfect)',
    get = function(s, k)
      local c = clicks(s, 'fast', k)
      return c and c.events / c.clicks
    end},
  {id = 'worst', label = 'worst', fmt = '%d',
    help = 'fast spin: most events in one click',
    get = function(s, k)
      local c = clicks(s, 'fast', k)
      return c and c.worst
    end},
  {id = 'clicks', label = 'clicks', fmt = '%d', info = true,
    help = 'fast spin: clicks crossed (how much you spun, not a score)',
    get = function(s, k)
      local c = clicks(s, 'fast', k)
      return c and c.clicks
    end},
  {id = 'lua_rate', label = 'Lua ev/s', fmt = '%.0f',
    help = 'fast spin: enc() calls per second that scripts received',
    get = function(s, k)
      local n, dur = 0, 0
      for _, p in ipairs(phases(s, 'fast', k)) do
        local m = knob_m(p, 'norns', k)
        if m then n = n + m.events; dur = dur + (p.duration_s or 0) end
      end
      if dur <= 0 then return nil end
      return n / dur
    end},
  {id = 'fcount', label = 'fcount err', kind = 'zero', fmt = '%+d',
    help = 'fast count: steps minus turns x slow steps/turn',
    get = function(s, k) return derived_sum(phases(s, 'fcount', k), k, 'error') end},
  {id = 'spt', label = 'st/turn', fmt = '%.1f', info = true,
    help = 'slow turns: steps per full turn',
    get = function(s, k)
      local n, total = 0, 0
      for _, p in ipairs(counted(s, k)) do
        local d = p.derived and p.derived[k]
        if d and d.steps_per_turn then n = n + 1; total = total + d.steps_per_turn end
      end
      return n > 0 and total / n or nil
    end},
  {id = 'spd', label = 'st/det', kind = 'closeness',
    help = 'slow count: steps per detent (older sessions)',
    get = function(s, k)
      local n, total = 0, 0
      for _, p in ipairs(counted(s, k)) do
        local d = p.derived and p.derived[k]
        if d and d.steps_per_detent then n = n + 1; total = total + d.steps_per_detent end
      end
      return n > 0 and total / n or nil
    end},
  {id = 'count_err', label = 'ccw-cw', kind = 'zero', fmt = '%+d',
    help = 'slow turns: ccw steps minus cw steps',
    get = function(s, k) return derived_sum(counted(s, k), k, 'error') end},
  {id = 'wrong', label = 'wrong dir', fmt = '%d',
    help = 'slow turns: wrong-direction steps mid-turn',
    get = function(s, k)
      return sum(counted(s, k), function(p)
        local d = p.derived and p.derived[k]
        if not d then return nil end
        return d.wrong_other or d.wrong -- regrip backtracks don't count
      end)
    end},
  {id = 'idle', label = 'idle st', fmt = '%d',
    help = 'idle: steps with hands off',
    get = function(s, k) return layer_sum(s, 'idle', k, metrics.steps) end},
  {id = 'touch', label = 'touch st', fmt = '%d',
    help = 'touch: steps while wiggling without turning',
    get = function(s, k) return layer_sum(s, 'touch', k, metrics.steps) end},
  {id = 'slow_rev', label = 'slow rev', fmt = '%d',
    help = 'slow: reversals inside a detent',
    get = function(s, k)
      -- reversals after a pause are the hand (one detent per blink)
      return layer_sum(s, 'slow', k, function(m) return m.rev - (m.paused_rev or 0) end)
    end},
  {id = 'tap', label = 'tap st', fmt = '%d',
    help = 'tap: steps from tapping the case',
    get = function(s, k) return layer_sum(s, 'tap', k, metrics.steps) end},
  {id = 'lat', label = 'lat us', fmt = '%.0f', info = true,
    help = 'slow turns: kernel to Lua latency, p50',
    get = function(s, k)
      local n, total = 0, 0
      for _, p in ipairs(counted(s, k)) do
        local d = p.derived and p.derived[k]
        if d and d.lat_p50 then n = n + 1; total = total + d.lat_p50 end
      end
      return n > 0 and total / n or nil
    end},
}

M.by_id = {}
for _, m in ipairs(M.metrics) do M.by_id[m.id] = m end

local function badness(m, v)
  if m.kind == 'higher' then return -v end
  if m.kind == 'closeness' then return math.abs(v - math.floor(v + 0.5)) end
  if m.kind == 'zero' then return math.abs(v) end
  return v
end

local function n_knobs(a, b)
  return math.max(a.meta.n_knobs or 0, b and b.meta.n_knobs or 0)
end

--- One session as a table: rows = metrics with data, columns = knobs.
-- @return {n_knobs = n, rows = {{id, label, help, metric, values = {[k] = v}}}}
function M.table(s)
  local n = n_knobs(s)
  local rows = {}
  for _, m in ipairs(M.metrics) do
    local values, any = {}, false
    for k = 1, n do
      values[k] = m.get(s, k)
      if values[k] ~= nil then any = true end
    end
    if any then
      table.insert(rows, {id = m.id, label = m.label, help = m.help, metric = m, values = values})
    end
  end
  return {n_knobs = n, rows = rows}
end

--- Rows comparing summaries a and b.
-- @return list of {knob, id, label, a, b, delta, mark, metric}; mark is
--   '+' (b better), '-' (b worse), '=' or '' (not comparable, or info only)
function M.rows(a, b)
  local rows = {}
  for k = 1, n_knobs(a, b) do
    for _, m in ipairs(M.metrics) do
      local va, vb = m.get(a, k), m.get(b, k)
      if va ~= nil or vb ~= nil then
        local row = {knob = k, id = m.id, label = m.label, a = va, b = vb, mark = '', metric = m}
        if va ~= nil and vb ~= nil then
          row.delta = vb - va
          if not m.info then
            local ba, bb = badness(m, va), badness(m, vb)
            if math.abs(bb - ba) < 1e-9 then row.mark = '='
            elseif bb < ba then row.mark = '+'
            else row.mark = '-' end
          end
        end
        table.insert(rows, row)
      end
    end
  end
  return rows
end

--- Format a metric value; m is a metric or anything with .metric.
-- signed: always show the sign (for deltas)
function M.fmt(v, m, signed)
  if v == nil then return '-' end
  m = m and (m.metric or m) or {}
  if m.kind == 'closeness' and not signed then return metrics.fmt_spd(v) end
  local f = m.fmt or '%.2f'
  if signed and not f:find('+', 1, true) then f = '%+' .. f:sub(2) end
  if f:find('d') then v = math.floor(v + 0.5) end
  return string.format(f, v)
end

return M
