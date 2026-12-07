-- enc-lab capture: kernel helper lifecycle, OSC input, norns-layer input.
--
-- Two layers, one time base (microseconds since `epoch`, whole seconds of
-- the realtime clock at init):
--   kernel: /enclab/ev from lib/enclab_helper.py (evdev timestamps)
--   norns:  the script's enc(n, d) with accel off and sens 1 (util.time())

local C = {}

local HOST = '127.0.0.1'
local MATRON_PORT = 10111

C.kernel = {
  status = 'off',   -- off | starting | on | manual | failed
  n_knobs = nil, names = {}, pid = nil, mode = nil, clock = nil,
  last_seen = nil, reason = nil,
}
C.epoch = 0
C.on_event = function(_layer, _e) end
C.on_status = function() end

local opts = {}
local heartbeat_clock = nil
local started_at = nil

local function now() return util.time() end

local function set_status(s, reason)
  C.kernel.status = s
  C.kernel.reason = reason
  C.on_status()
end

function C.helper_path()
  return opts.script_dir .. 'lib/enclab_helper.py'
end

--- The command that starts the helper, for the screen and the README.
function C.helper_command(detach)
  local cmd = string.format("python3 '%s' --port %d --listen %d",
    C.helper_path(), MATRON_PORT, opts.port)
  if detach then
    -- the 3.x sidecar waits for the shell, and the shell waits for nothing:
    -- setsid leaves the sidecar's process group, the redirections close its pipe
    cmd = 'setsid nohup ' .. cmd .. ' </dev/null >/tmp/enclab_helper.log 2>&1 &'
  end
  return cmd
end

local function send(path, args)
  osc.send({HOST, opts.port}, path, args)
end

function C.launch()
  started_at = now()
  set_status('starting')
  local t = now()
  os.execute(C.helper_command(true))
  local dt = now() - t
  if dt > 1 then print(string.format('enc-lab: helper launch took %.2f s', dt)) end
end

--- Start capturing.
-- @param o {port = helper UDP port, mode = 'auto'|'manual'|'off', script_dir}
function C.init(o)
  opts = o
  C.epoch = math.floor(now())
  if o.mode == 'auto' then
    C.launch()
  elseif o.mode == 'manual' then
    set_status('manual')
  else
    set_status('off')
  end
  if o.mode ~= 'off' then
    heartbeat_clock = clock.run(function()
      while true do
        send('/enclab/ping', {})
        local k = C.kernel
        local t = now()
        if k.status == 'on' and k.last_seen and t - k.last_seen > 4 then
          set_status(opts.mode == 'manual' and 'manual' or 'failed', 'helper stopped answering')
        elseif k.status == 'starting' and t - started_at > 10 then
          set_status('failed', 'no hello from helper')
        end
        clock.sleep(1)
      end
    end)
  end
end

function C.t_us_now()
  return math.floor((now() - C.epoch) * 1000000 + 0.5)
end

--- norns layer: call from the script's enc().
function C.handle_enc(n, d)
  C.on_event('norns', {k = n, v = d, t = C.t_us_now()})
end

--- kernel layer and helper status: call from osc.event.
-- @return true if the message was ours
function C.handle_osc(path, args, from)
  if path:sub(1, 8) ~= '/enclab/' then return false end
  local k = C.kernel
  -- only trust our own helper's port (OSC from elsewhere could fake events)
  if from and tonumber(from[2]) ~= opts.port then return true end
  k.last_seen = now()
  if path == '/enclab/ev' then
    if k.status ~= 'on' then set_status('on') end
    local knob, value, sec, usec = args[1], args[2], args[3], args[4]
    C.on_event('kernel', {k = knob, v = value,
      t = math.floor((sec - C.epoch) * 1000000 + usec)})
  elseif path == '/enclab/hello' then
    k.n_knobs = args[1]
    k.names = {}
    for name in tostring(args[2] or ''):gmatch('%S+') do table.insert(k.names, name) end
    k.pid = args[3]
    k.mode = args[4]
    set_status('on')
  elseif path == '/enclab/pong' then
    if k.status ~= 'on' then set_status('on') end
  elseif path == '/enclab/clock' then
    k.clock = args[1]
    C.on_status()
  elseif path == '/enclab/bye' then
    set_status(opts.mode == 'manual' and 'manual' or 'off', 'helper exited: ' .. tostring(args[1]))
  end
  return true
end

function C.kernel_on()
  return C.kernel.status == 'on'
end

--- Stop: tell the helper to quit; the heartbeat timeout is the fallback.
function C.stop()
  if heartbeat_clock then
    clock.cancel(heartbeat_clock)
    heartbeat_clock = nil
  end
  if opts.port and opts.mode ~= 'off' then
    send('/enclab/quit', {})
  end
end

return C
