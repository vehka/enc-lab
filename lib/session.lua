-- enc-lab sessions on disk. No norns globals: file system operations that
-- need the shell (mkdir, directory listing) are injected through M.fs, so the
-- module runs under plain lua5.3 in tests.
--
-- <root>/<YYMMDD-HHMMSS>_<label>/
--   events.csv   layer,phase,knob,value,t_us  (t_us from session start)
--   summary.lua  `return {...}`: loadable with loadfile or tab.load-style dofile
--   notes.txt    optional free text

local metrics = include and include('lib/metrics') or require('lib.metrics')

local M = {}

-- 1: first format
-- 2: click metrics (clicks, clean, bad_net, worst) in every layer's metrics
-- 3: counted turns are full turns (steps_per_turn, expected from earlier
--    phases) instead of D detents (steps_per_detent); older count phases
--    keep their stored numbers
M.FORMAT = 3

M.fs = {
  mkdir = function(path) os.execute('mkdir -p "' .. path .. '"') end,
  list = function(path)
    local out = {}
    local p = io.popen('ls -1 "' .. path .. '" 2>/dev/null')
    if p then
      for l in p:lines() do table.insert(out, l) end
      p:close()
    end
    return out
  end,
}

-- ---------------------------------------------------------------- serialize

local function is_ident(s)
  return type(s) == 'string' and s:match('^[%a_][%w_]*$') ~= nil
end

local function ser(v, indent, out)
  local t = type(v)
  if t == 'number' then
    if math.type(v) == 'integer' then
      table.insert(out, tostring(v))
    elseif v ~= v or v == math.huge or v == -math.huge then
      table.insert(out, 'nil')
    else
      table.insert(out, string.format('%.17g', v))
    end
  elseif t == 'string' then
    table.insert(out, string.format('%q', v))
  elseif t == 'boolean' then
    table.insert(out, tostring(v))
  elseif t == 'table' then
    local pad = string.rep('  ', indent + 1)
    table.insert(out, '{\n')
    -- array part first, then sorted keys, so files diff well
    local n = #v
    for i = 1, n do
      table.insert(out, pad)
      ser(v[i], indent + 1, out)
      table.insert(out, ',\n')
    end
    local keys = {}
    for k in pairs(v) do
      if not (math.type(k) == 'integer' and k >= 1 and k <= n) then
        table.insert(keys, k)
      end
    end
    table.sort(keys, function(a, b)
      if type(a) == type(b) then return a < b end
      return type(a) == 'number'
    end)
    for _, k in ipairs(keys) do
      table.insert(out, pad)
      if is_ident(k) then
        table.insert(out, k)
      else
        table.insert(out, '[')
        ser(k, indent + 1, out)
        table.insert(out, ']')
      end
      table.insert(out, ' = ')
      ser(v[k], indent + 1, out)
      table.insert(out, ',\n')
    end
    table.insert(out, string.rep('  ', indent) .. '}')
  else
    table.insert(out, 'nil')
  end
end

function M.serialize(v)
  local out = {'return '}
  ser(v, 0, out)
  table.insert(out, '\n')
  return table.concat(out)
end

-- ---------------------------------------------------------------- load

local function fill(t, defaults)
  for k, d in pairs(defaults) do
    if t[k] == nil then
      if type(d) == 'table' then t[k] = fill({}, d) else t[k] = d end
    elseif type(d) == 'table' and type(t[k]) == 'table' then
      fill(t[k], d)
    end
  end
  return t
end

M.defaults = {
  meta = {
    format = M.FORMAT, label = '', date = '', hostname = '', version = '',
    platform = 0, is_shield = false, knob_names = {}, n_knobs = 0,
    detents = 20, bounce_ms = 10, protocol = '', helper = false,
    kernel_clock = '', script_version = '', status = 'incomplete',
  },
  phases = {},
  order = {},
}

--- Format 1 -> 2: recompute each phase's metrics from events.csv (adds the
-- click metrics) and redo the verdicts with the current rules. Derived
-- numbers (steps per detent, latency, drops) are kept.
local function from_events(s, dir)
  local ev = M.load_events(dir)
  if not ev then return end
  local bounce_us = (s.meta.bounce_ms or 10) * 1000
  for tag, p in pairs(s.phases) do
    for layer in pairs(p.layers or {}) do
      local list = ev[layer] and ev[layer][tag] or {}
      p.layers[layer] = metrics.compute(list, bounce_us, s.meta.n_knobs)
    end
    local measured = p.layers and (p.layers.kernel or p.layers.norns)
    if measured and p.kind then
      p.verdict = metrics.verdict(p.kind, p.knob, measured, p.derived or {})
    end
  end
  s.meta.migrated = 'format 1 to 2 from events.csv'
end

--- Bring a loaded summary up to the current format.
-- @param dir the session directory, for migrations that need events.csv
function M.upgrade(s, dir)
  local loaded = type(s) == 'table' and s.meta and s.meta.format
  s = fill(type(s) == 'table' and s or {}, M.defaults)
  if loaded and loaded < 2 and dir then from_events(s, dir) end
  s.meta.format = M.FORMAT
  return s
end

function M.read_file(path)
  local f = io.open(path, 'r')
  if not f then return nil end
  local s = f:read('a')
  f:close()
  return s
end

function M.write_file(path, text, mode)
  local f, err = io.open(path, mode or 'w')
  if not f then return nil, err end
  f:write(text)
  f:close()
  return true
end

function M.load_summary(dir)
  local chunk = loadfile(dir .. 'summary.lua', 't', {})
  if not chunk then return nil end
  local ok, s = pcall(chunk)
  if not ok or type(s) ~= 'table' then return nil end
  return M.upgrade(s, dir)
end

-- ---------------------------------------------------------------- session

local Session = {}
Session.__index = Session

function M.clean_label(label)
  label = tostring(label or ''):gsub('[^%w%-_.]+', '-'):gsub('^%-+', ''):gsub('%-+$', '')
  if label == '' then label = 'run' end
  return label:sub(1, 40)
end

--- Create a new session directory.
-- @param root sessions directory, with trailing slash
-- @param label user label (sanitized)
-- @param time os.time() value for the id (optional)
function M.new(root, label, time)
  local self = setmetatable({}, Session)
  self.label = M.clean_label(label)
  self.id = os.date('%y%m%d-%H%M%S', time) .. '_' .. self.label
  self.dir = root .. self.id .. '/'
  M.fs.mkdir(self.dir)
  self.buffer = {}
  local ok, err = M.write_file(self.dir .. 'events.csv', 'layer,phase,knob,value,t_us\n')
  if not ok then return nil, err end
  return self
end

--- Queue events of one layer/phase for writing.
function Session:add_events(layer, phase, events)
  local b = self.buffer
  for _, e in ipairs(events) do
    b[#b + 1] = string.format('%s,%s,%d,%d,%d\n', layer, phase, e.k, e.v, e.t)
  end
end

function Session:flush()
  if #self.buffer == 0 then return true end
  local ok, err = M.write_file(self.dir .. 'events.csv', table.concat(self.buffer), 'a')
  if ok then self.buffer = {} end
  return ok, err
end

function Session:save_summary(summary)
  return M.write_file(self.dir .. 'summary.lua', M.serialize(summary))
end

-- ---------------------------------------------------------------- listing

--- Session ids under root, newest first.
function M.list(root)
  local out = {}
  for _, name in ipairs(M.fs.list(root)) do
    name = name:gsub('/$', '')
    if name:match('^%d%d%d%d%d%d%-%d%d%d%d%d%d_') then table.insert(out, name) end
  end
  table.sort(out, function(a, b) return a > b end)
  return out
end

--- Read events.csv back: layer -> phase -> list of {k, v, t}.
function M.load_events(dir)
  local f = io.open(dir .. 'events.csv', 'r')
  if not f then return nil end
  local out = {}
  f:read('l') -- header
  for line in f:lines() do
    local layer, phase, k, v, t = line:match('^([^,]+),([^,]+),(%-?%d+),(%-?%d+),(%-?%d+)')
    if layer then
      out[layer] = out[layer] or {}
      out[layer][phase] = out[layer][phase] or {}
      table.insert(out[layer][phase], {k = tonumber(k), v = tonumber(v), t = tonumber(t)})
    end
  end
  f:close()
  return out
end

function M.read_notes(dir)
  return M.read_file(dir .. 'notes.txt')
end

function M.write_notes(dir, text)
  return M.write_file(dir .. 'notes.txt', text .. '\n')
end

return M
