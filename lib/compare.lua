-- enc-lab compare: two session summaries -> comparison rows.
-- No norns globals: runs under plain lua5.3.

local metrics = include and include('lib/metrics') or require('lib.metrics')

local M = {}

local function steps(phase, layer, k)
  if not phase then return nil end
  local l = phase.layers and phase.layers[layer]
  if not l then return nil end
  return metrics.steps(l[k])
end

local function layer_of(s)
  return s.meta.helper and 'kernel' or 'norns'
end

-- sum a per-knob field over phases matching a predicate; nil if none matched
local function sum_phases(s, k, pred, get)
  local total, seen = 0, false
  for tag, p in pairs(s.phases) do
    if pred(tag, p) then
      local v = get(p)
      if v then total = total + v; seen = true end
    end
  end
  return seen and total or nil
end

M.metrics = {
  {
    id = 'idle', label = 'idle st',
    get = function(s, k)
      return sum_phases(s, k, function(_, p) return p.id == 'idle' end,
        function(p) return steps(p, layer_of(s), k) end)
    end,
  },
  {
    id = 'touch', label = 'touch st',
    get = function(s, k)
      return sum_phases(s, k, function(_, p) return p.id == 'touch' and p.knob == k end,
        function(p) return steps(p, layer_of(s), k) end)
    end,
  },
  {
    id = 'spd', label = 'st/det', closeness = true,
    get = function(s, k)
      local n, total = 0, 0
      for _, p in pairs(s.phases) do
        if (p.id == 'cw' or p.id == 'ccw') and p.knob == k then
          local d = p.derived and p.derived[k]
          if d and d.steps_per_detent then
            n = n + 1; total = total + d.steps_per_detent
          end
        end
      end
      return n > 0 and total / n or nil
    end,
  },
  {
    id = 'wrong', label = 'wrong dir',
    get = function(s, k)
      return sum_phases(s, k,
        function(_, p) return (p.id == 'cw' or p.id == 'ccw') and p.knob == k end,
        function(p)
          local d = p.derived and p.derived[k]
          if not d then return nil end
          return d.wrong_other or d.wrong -- regrip backtracks don't count
        end)
    end,
  },
  {
    id = 'slow_rev', label = 'slow rev',
    get = function(s, k)
      return sum_phases(s, k, function(_, p) return p.id == 'slow' and p.knob == k end,
        function(p)
          local l = p.layers[layer_of(s)]
          -- reversals after a pause are the hand (one detent per blink), not the encoder
          return l and l[k] and (l[k].rev - (l[k].paused_rev or 0))
        end)
    end,
  },
  {
    id = 'fast_rev', label = 'fast rev',
    get = function(s, k)
      return sum_phases(s, k,
        function(_, p) return p.knob == k end,
        function(p)
          local l = p.layers[layer_of(s)]
          return l and l[k] and l[k].fast_rev
        end)
    end,
  },
  {
    id = 'tap', label = 'tap st',
    get = function(s, k)
      return sum_phases(s, k, function(_, p) return p.id == 'tap' end,
        function(p) return steps(p, layer_of(s), k) end)
    end,
  },
  {
    id = 'drop', label = 'drop %', percent = true,
    get = function(s, k)
      if not s.meta.helper then return nil end
      local ks, ns = 0, 0
      for _, p in pairs(s.phases) do
        ks = ks + (steps(p, 'kernel', k) or 0)
        ns = ns + (steps(p, 'norns', k) or 0)
      end
      if ks == 0 then return nil end
      return math.max(0, (ks - ns) / ks) * 100
    end,
  },
}

local function badness(m, v)
  if v == nil then return nil end
  if m.closeness then return math.abs(v - math.floor(v + 0.5)) end
  return v
end

--- Rows comparing summaries a and b.
-- @return list of {knob, id, label, a, b, delta, mark}; mark is '+' (b better),
--   '-' (b worse), '=' or '' (not comparable)
function M.rows(a, b)
  local n = math.max(a.meta.n_knobs or 0, b.meta.n_knobs or 0)
  local rows = {}
  for k = 1, n do
    for _, m in ipairs(M.metrics) do
      local va, vb = m.get(a, k), m.get(b, k)
      if va ~= nil or vb ~= nil then
        local row = {knob = k, id = m.id, label = m.label, a = va, b = vb, mark = '',
          percent = m.percent, closeness = m.closeness}
        if va ~= nil and vb ~= nil then
          row.delta = vb - va
          local ba, bb = badness(m, va), badness(m, vb)
          if math.abs(bb - ba) < 1e-9 then row.mark = '='
          elseif bb < ba then row.mark = '+'
          else row.mark = '-' end
        end
        table.insert(rows, row)
      end
    end
  end
  return rows
end

function M.fmt(v, row)
  if v == nil then return '-' end
  if row and row.closeness then return metrics.fmt_spd(v) end
  if row and row.percent then return string.format('%.1f', v) end
  if math.type(v) == 'integer' or v == math.floor(v) then
    return string.format('%d', math.floor(v))
  end
  return string.format('%.2f', v)
end

return M
