-- enc-lab view: pages and drawing. Every function draws into the current
-- frame; enc-lab.lua's redraw() clears the screen and calls screen.update().

local compare = include('lib/compare')

local V = {}

V.LIVE_WINDOW_S = 4

local function trunc(s, px)
  s = tostring(s)
  if screen.text_extents(s) <= px then return s end
  while #s > 1 and screen.text_extents(s .. '~') > px do s = s:sub(1, -2) end
  return s .. '~'
end
V.trunc = trunc

local function text(x, y, s, level)
  screen.level(level or 15)
  screen.move(x, y)
  screen.text(s)
end

local function text_right(x, y, s, level)
  screen.level(level or 15)
  screen.move(x, y)
  screen.text_right(s)
end

local function header(title, right)
  text(0, 6, title, 15)
  if right then text_right(127, 6, trunc(right, 80), 4) end
  screen.level(2)
  screen.move(0, 9)
  screen.line(128, 9)
  screen.stroke()
end

local function footer(s)
  text(0, 63, s, 4)
end

local function kernel_text(k)
  if k.status == 'on' then
    local s = 'kernel: on'
    if k.mode and k.mode ~= 'evdev' then s = s .. ' (' .. k.mode .. ')' end
    return s
  end
  return 'kernel: ' .. k.status
end

-- ---------------------------------------------------------------- HOME

V.home_items = {'new run', 'live', 'sessions', 'compare'}

function V.home(app)
  header('ENC-LAB', app.version)
  local k = app.capture.kernel
  text(0, 18, trunc(app.hostname .. '  ' .. app.norns_version .. '  ' .. app.n_knobs .. ' knobs', 128), 4)
  text(0, 27, kernel_text(k), k.status == 'on' and 15 or 8)
  if k.status ~= 'on' and k.reason then
    text(0, 36, trunc(k.reason, 128), 4)
  elseif k.clock then
    text(0, 36, 'evdev clock: ' .. k.clock, 4)
  end
  if app.last_session then
    text(0, 45, trunc('last: ' .. app.last_session, 128), 4)
  end
  for i, item in ipairs(V.home_items) do
    local x = (i - 1) % 2 == 0 and 0 or 64
    local y = i <= 2 and 54 or 63
    local sel = i == app.home_sel
    text(x, y, (sel and '> ' or '  ') .. item, sel and 15 or 4)
  end
end

-- ---------------------------------------------------------------- LIVE

function V.live(app, now_us)
  local layer = app.live_layer
  header('LIVE ' .. layer, 'K2 home K3 reset')
  local n = app.n_knobs
  local row_h = math.floor(54 / n)
  local x0, x1 = 44, 127
  local span = V.LIVE_WINDOW_S * 1000000
  for k = 1, n do
    local s = app.live[k]
    local top = 10 + (k - 1) * row_h
    local mid = top + math.floor(row_h / 2)
    local flash = s.flash_until and now_us < s.flash_until
    if flash then
      screen.level(3)
      screen.rect(0, top, 42, row_h - 1)
      screen.fill()
    end
    text(0, top + 7, 'E' .. k, 15)
    text_right(41, top + 7, string.format('%+d', s.net), 15)
    local gap = s.last_gap_us and string.format('%.1fms', s.last_gap_us / 1000) or '-'
    if row_h >= 15 then -- room for a second line (3 knobs)
      text(0, top + 14, trunc(string.format('r%d f%d %s', s.rev, s.fast, gap), 42), 4)
    end
    -- time axis
    screen.level(1)
    screen.move(x0, mid)
    screen.line(x1, mid)
    screen.stroke()
    local h = math.max(2, math.floor(row_h / 2) - 1)
    for i = #s.ticks, 1, -1 do
      local e = s.ticks[i]
      local age = now_us - e.t
      if age > span then break end
      local x = x1 - math.floor(age / span * (x1 - x0))
      screen.level(e.fast and 15 or e.rev and 10 or 4)
      if e.v > 0 then
        screen.rect(x, mid - h, 1, h)
      else
        screen.rect(x, mid + 1, 1, h)
      end
      screen.fill()
    end
  end
end

-- ---------------------------------------------------------------- RUN

local level_word = {ok = 'OK', warn = 'WARN', fail = 'FAIL'}

function V.run(app, blink_on)
  local r = app.run.runner
  if r.state == 'done' then
    header('RUN complete', app.run.session.id)
    local c = {ok = 0, warn = 0, fail = 0}
    for _, tag in ipairs(app.run.summary.order) do
      local p = app.run.summary.phases[tag]
      c[p.verdict.level] = c[p.verdict.level] + 1
    end
    text(0, 22, string.format('%d phases', #app.run.summary.order), 15)
    text(0, 32, string.format('ok %d  warn %d  fail %d', c.ok, c.warn, c.fail), 15)
    footer('K2 home  K3 summary')
    return
  end
  local step = r:step()
  local label = step.phase.id .. (step.knob and (' E' .. step.knob) or '')
  header(string.format('RUN %d/%d', r.i, #r.steps), label)
  local lines = app.run.instruction

  if r.state == 'intro' then
    for i, l in ipairs(lines) do text(0, 10 + i * 10, l, 15) end
    footer((r.i > 1 and 'K2 back  ' or 'hold K2 quit  ') .. 'K3 start')
  elseif r.state == 'settle' then
    text(0, 22, 'hands off...', 15)
    screen.font_size(16)
    text(0, 46, string.format('%d', math.ceil(r:remaining())), 15)
    screen.font_size(8)
    footer('K2 cancel')
  elseif r.state == 'capture' then
    text(0, 18, trunc(lines[1], 128), 4)
    local count, target = app.run.live_count()
    screen.font_size(16)
    text(0, 42, count, 15)
    screen.font_size(8)
    if target then text(64, 42, target, 4) end
    local rem = r:remaining()
    if rem then
      text_right(127, 42, string.format('%ds', math.ceil(rem)), 15)
    else
      text_right(127, 42, string.format('%ds', math.floor(r:elapsed())), 4)
    end
    if step.phase.blink and blink_on then
      screen.level(15)
      screen.rect(116, 12, 11, 11)
      screen.fill()
    end
    text(0, 54, trunc(app.run.layer_text(), 128), 4)
    footer(step.phase.timed and 'K2 abort' or 'K2 abort  K3 done')
  elseif r.state == 'verdict' then
    local v = r.verdict
    screen.font_size(16)
    text(0, 28, level_word[v.level], v.level == 'ok' and 15 or 10)
    screen.font_size(8)
    -- wrapped; what doesn't fit is in the session summary's phase detail
    local y = 38
    for i, l in ipairs(v.lines) do
      for _, w in ipairs(V.wrap(l, 128)) do
        if y > 56 then break end
        text(0, y, w, i == 1 and 15 or 8)
        y = y + 8
      end
    end
    footer('K2 redo  K3 next')
  end
end

-- ---------------------------------------------------------------- SESSIONS

local function list_window(n, sel, rows)
  local first = math.max(1, math.min(sel - math.floor(rows / 2), n - rows + 1))
  return first, math.min(n, first + rows - 1)
end

function V.sessions(app)
  local s = app.sessions
  header('SESSIONS', #s.list .. '')
  if #s.list == 0 then
    text(0, 30, 'no sessions yet', 4)
    return
  end
  local first, last = list_window(#s.list, s.sel, 5)
  for i = first, last do
    local y = 10 + (i - first + 1) * 9
    local id = s.list[i]
    local mark = (id == s.a and 'A') or (id == s.b and 'B') or ''
    local sel = i == s.sel
    text(0, y, mark, 15)
    text(8, y, trunc(id, 120), sel and 15 or 4)
  end
  footer('K2 mark A/B  K3 open')
end

-- ---------------------------------------------------------------- SUMMARY

function V.summary(app)
  local v = app.summary_view
  local s = v.summary
  header(trunc(v.id, 100), s.meta.status ~= 'complete' and s.meta.status or nil)
  local rows = v.rows
  local first, last = list_window(#rows, v.sel, 5)
  for i = first, last do
    local y = 10 + (i - first + 1) * 9
    local r = rows[i]
    local sel = i == v.sel
    text(0, y, r.tag, sel and 15 or 8)
    local x = 34
    if r.kind == 'phase' then
      text(34, y, level_word[r.level] or '', r.level == 'ok' and 4 or 15)
      x = 58
    end
    text(x, y, trunc(r.line, 128 - x), sel and 15 or 4)
  end
  local r = rows[v.sel]
  footer('K2 back  K3 ' .. (r and r.kind == 'notes' and 'edit notes' or 'open'))
end

-- ---------------------------------------------------------------- DETAIL

-- split text into lines that fit `px` pixels, at spaces where possible
local function wrap(s, px)
  local out, line = {}, ''
  for word in tostring(s):gmatch('%S+') do
    local try = line == '' and word or (line .. ' ' .. word)
    if screen.text_extents(try) <= px then
      line = try
    else
      if line ~= '' then table.insert(out, line) end
      -- a single word wider than the screen: cut it
      while screen.text_extents(word) > px do
        local n = #word
        while n > 1 and screen.text_extents(word:sub(1, n)) > px do n = n - 1 end
        table.insert(out, word:sub(1, n))
        word = word:sub(n + 1)
      end
      line = word
    end
  end
  if line ~= '' then table.insert(out, line) end
  if #out == 0 then out[1] = '' end
  return out
end
V.wrap = wrap

local function detail_table(app)
  local dt = app.detail
  local t = dt.table
  header(trunc(dt.title, 80), dt.popup and 'K3 close' or 'K3 more')
  local n = t.n_knobs
  local col_w = math.floor((128 - 44) / math.max(1, n))
  for k = 1, n do
    text_right(44 + k * col_w - 1, 17, 'E' .. k, 15)
  end
  local visible = 4
  local first = util.clamp(dt.scroll, 1, math.max(1, #t.rows - visible + 1))
  dt.scroll = first
  for i = first, math.min(#t.rows, first + visible - 1) do
    local r = t.rows[i]
    local y = 17 + (i - first + 1) * 9
    text(0, y, r.label, r.metric.info and 4 or 8)
    for k = 1, n do
      text_right(44 + k * col_w - 1, y, compare.fmt(r.values[k], r), r.metric.info and 4 or 15)
    end
  end
  local r = t.rows[first]
  if not r then return end
  if dt.popup then
    -- the top row's whole description, over the table
    local lines = wrap(r.help, 118)
    local h = 13 + #lines * 8
    local y0 = math.max(11, 62 - h)
    screen.level(0)
    screen.rect(0, y0 - 1, 128, h + 2)
    screen.fill()
    screen.level(8)
    screen.rect(1.5, y0 + 0.5, 125, h - 1)
    screen.stroke()
    text(5, y0 + 8, r.label, 15)
    for i, l in ipairs(lines) do text(5, y0 + 8 + i * 8, l, 15) end
  else
    text(0, 63, trunc(r.help, 128), 4)
  end
end

function V.detail(app)
  local dt = app.detail
  if dt.table then return detail_table(app) end
  -- wrap once per visit; the font doesn't change
  if not dt.wrapped then
    dt.wrapped = {}
    for _, l in ipairs(dt.lines) do
      for _, w in ipairs(wrap(l, 128)) do table.insert(dt.wrapped, w) end
    end
  end
  header(dt.title, level_word[dt.level] or nil)
  local visible = 5
  local first = util.clamp(dt.scroll, 1, math.max(1, #dt.wrapped - visible + 1))
  dt.scroll = first
  for i = first, math.min(#dt.wrapped, first + visible - 1) do
    local l = dt.wrapped[i]
    text(0, 10 + (i - first + 1) * 9, l, l:sub(1, 2) == '--' and 4 or 15)
  end
  local more = #dt.wrapped > visible
  footer('K2 back' .. (more and string.format('  E2 scroll %d/%d', first, #dt.wrapped - visible + 1) or ''))
end

-- ---------------------------------------------------------------- COMPARE

function V.compare(app)
  local c = app.compare
  if not c.rows then
    header('COMPARE')
    text(0, 24, 'mark sessions A and B', 4)
    text(0, 33, 'on the SESSIONS page', 4)
    return
  end
  header('A vs B', 'E2 scroll')
  text(0, 17, trunc('A ' .. c.a_id, 128), 4)
  text(0, 25, trunc('B ' .. c.b_id, 128), 4)
  local first, last = list_window(#c.rows, c.sel, 4)
  for i = first, last do
    local y = 26 + (i - first + 1) * 9
    local r = c.rows[i]
    local sel = i == c.sel
    text(0, y, 'E' .. r.knob, sel and 15 or 4)
    text(12, y, r.label, sel and 15 or 8)
    text_right(78, y, compare.fmt(r.a, r), 8)
    text_right(100, y, compare.fmt(r.b, r), 15)
    text_right(121, y, r.delta and compare.fmt(r.delta, r, true) or '', 4)
    text_right(127, y, r.mark, r.mark == '-' and 15 or 8)
  end
end

return V
