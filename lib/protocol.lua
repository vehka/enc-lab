-- enc-lab protocol: test phases as data, and the guided runner.
-- No norns globals: time and settings are injected, so it runs under lua5.3.

local M = {}

-- kind: what the verdict measures; per_knob: once per encoder;
-- timed: ends by itself after `duration` (a param id or seconds);
-- settle: seconds before capture starts (hands leave the unit after K3);
-- quick: part of the quick protocol.
M.phases = {
  {id = 'idle', kind = 'idle', per_knob = false, timed = true, duration = 'enclab_idle_s',
    settle = 3, quick = true,
    text = {'hands off the unit', 'any step = drift'}},
  {id = 'touch', kind = 'touch', per_knob = true, timed = true, duration = 'enclab_touch_s',
    settle = 2, quick = false,
    text = {'rest a finger on E%d,', 'wiggle without turning'}},
  {id = 'cw', kind = 'count', dir = 1, per_knob = true, timed = false, settle = 0, quick = true,
    turns = 1,
    text = {'mark E%d, turn it ONE', 'full turn clockwise, slowly', 'pausing to regrip is ok', 'K3 when done'}},
  {id = 'ccw', kind = 'count', dir = -1, per_knob = true, timed = false, settle = 0, quick = true,
    turns = 1,
    text = {'turn E%d back ONE full', 'turn (ccw), slowly', 'pausing to regrip is ok', 'K3 when done'}},
  {id = 'slow', kind = 'slow', per_knob = true, timed = false, settle = 0, quick = false,
    blink = 1,
    text = {'turn E%d clockwise,', 'one detent per blink,', 'K3 when done'}},
  {id = 'fast', kind = 'fast', per_knob = true, timed = true, duration = 'enclab_fast_s',
    settle = 0, quick = true,
    text = {'spin E%d fast', 'both ways'}},
  {id = 'fcount', kind = 'fcount', dir = 1, per_knob = true, timed = false, settle = 0,
    quick = true, turns = 'enclab_fcount_turns',
    text = {'spin E%d FAST clockwise', 'exactly %T full turns', '(use the mark), regrip ok', 'K3 when done'}},
  {id = 'tap', kind = 'tap', per_knob = false, timed = true, duration = 'enclab_tap_s',
    settle = 2, quick = false,
    text = {'tap the case', 'near the encoders'}},
}

M.by_id = {}
for _, p in ipairs(M.phases) do M.by_id[p.id] = p end

function M.tag(phase, knob)
  return knob and (phase.id .. '.' .. knob) or phase.id
end

--- Expand the protocol into steps.
-- @param mode 'quick' or 'full'
-- @param n_knobs number of encoders
-- @return list of {phase, knob (or nil), tag}
function M.steps(mode, n_knobs)
  local out = {}
  for _, p in ipairs(M.phases) do
    if mode == 'full' or p.quick then
      if p.per_knob then
        for k = 1, n_knobs do
          table.insert(out, {phase = p, knob = k, tag = M.tag(p, k)})
        end
      else
        table.insert(out, {phase = p, tag = M.tag(p)})
      end
    end
  end
  return out
end

--- Full turns a counted phase asks for (nil for other phases).
-- @param fcount_turns the fast count's turns setting
function M.turns(phase, fcount_turns)
  if type(phase.turns) == 'string' then return fcount_turns or 1 end
  return phase.turns
end

function M.instruction(step, fcount_turns)
  local lines = {}
  for _, l in ipairs(step.phase.text) do
    l = l:gsub('%%d', tostring(step.knob or ''))
      :gsub('%%T', tostring(M.turns(step.phase, fcount_turns) or ''))
    table.insert(lines, l)
  end
  return lines
end

-- ---------------------------------------------------------------- runner
--
-- states: intro -> settle -> capture -> verdict -> (next step) intro ... done
--   intro:   instruction shown, K3 = start, K2 = back one step
--   settle:  hands leave the unit, not recorded; K2 = back to intro
--   capture: recording; timed phases end by themselves, others on K3;
--            K2 = abandon this attempt (back to intro)
--   verdict: K3 = accept and next, K2 = redo
--   done:    all steps accepted

local Runner = {}
Runner.__index = Runner

--- @param opts table:
--   steps        from M.steps
--   now()        seconds (float)
--   duration(p)  seconds for a timed phase
--   finish(step, events, t0, t1) -> verdict {level, lines}; called at capture end
--   accept(step) called when the user moves on from a verdict
--   done()       called after the last step is accepted
function M.runner(opts)
  local self = setmetatable({}, Runner)
  self.opts = opts
  self.steps = opts.steps
  self.i = 1
  self.state = 'intro'
  self.events = {kernel = {}, norns = {}}
  return self
end

function Runner:step() return self.steps[self.i] end

function Runner:remaining()
  local now = self.opts.now()
  if self.state == 'settle' then return math.max(0, self.until_t - now) end
  if self.state == 'capture' and self.until_t then return math.max(0, self.until_t - now) end
  return nil
end

function Runner:elapsed()
  if self.state == 'capture' then return self.opts.now() - self.t0 end
  return 0
end

function Runner:_start_capture()
  local step = self:step()
  self.state = 'capture'
  self.events = {kernel = {}, norns = {}}
  self.t0 = self.opts.now()
  self.until_t = step.phase.timed and (self.t0 + self.opts.duration(step.phase)) or nil
end

function Runner:_end_capture()
  local step = self:step()
  self.t1 = self.opts.now()
  self.verdict = self.opts.finish(step, self.events, self.t0, self.t1)
  self.state = 'verdict'
  self.until_t = nil
end

--- Record an event while capturing. layer: 'kernel' or 'norns'.
-- @return true if recorded
function Runner:event(layer, e)
  if self.state ~= 'capture' then return false end
  table.insert(self.events[layer], e)
  return true
end

--- Advance timers. Call often (10 Hz or more).
-- @return true if the state changed
function Runner:tick()
  local now = self.opts.now()
  if self.state == 'settle' and now >= self.until_t then
    self:_start_capture()
    return true
  elseif self.state == 'capture' and self.until_t and now >= self.until_t then
    self:_end_capture()
    return true
  end
  return false
end

--- Key press (z == 1 only).
function Runner:key(n)
  local s = self.state
  if n == 3 then
    if s == 'intro' then
      local settle = self:step().phase.settle or 0
      if settle > 0 then
        self.state = 'settle'
        self.until_t = self.opts.now() + settle
      else
        self:_start_capture()
      end
    elseif s == 'capture' and not self:step().phase.timed then
      self:_end_capture()
    elseif s == 'verdict' then
      if self.opts.accept then self.opts.accept(self:step()) end
      if self.i >= #self.steps then
        self.state = 'done'
        if self.opts.done then self.opts.done() end
      else
        self.i = self.i + 1
        self.state = 'intro'
        self.verdict = nil
      end
    end
  elseif n == 2 then
    if s == 'intro' then
      if self.i > 1 then self.i = self.i - 1 end
    elseif s == 'settle' or s == 'capture' or s == 'verdict' then
      self.state = 'intro'
      self.until_t = nil
      self.verdict = nil
      self.events = {kernel = {}, norns = {}}
    end
  end
end

return M
