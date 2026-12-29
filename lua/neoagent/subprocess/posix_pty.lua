local children = require("neoagent.subprocess.posix_child")
local streams = require("neoagent.subprocess.streams")
local validate = require("neoagent.subprocess.validate")

local M = {}

-- The platform owns terminal allocation and execution acknowledgement. It
-- transfers the PID as soon as the parent can supervise the process, even
-- when startup can still fail.
---@param callbacks Neoagent.SubprocessCallbacks
---@param launch fun(io: Neoagent.ProcessStreams, attach: fun(pid: integer))
---@param resize fun(columns: integer, rows: integer): true
---@param cleanup fun()
---@return Neoagent.SubprocessDriver
function M.new(callbacks, launch, resize, cleanup)
  local release = require("neoagent.subprocess.release").new(callbacks.released)
  local io = streams.new({
    output = callbacks.output,
    exited = callbacks.exited,
    closed = callbacks.closed,
    failed = callbacks.failed,
    input_failed = callbacks.input_failed,
    released = release.retain(),
  })
  ---@type Neoagent.PosixChild?
  local child
  local attached = false

  local function start()
    local watcher = children.new({
      exited = function(code, signal)
        callbacks.exited(code, signal)
        io.exited()
      end,
      output = callbacks.output,
      closed = callbacks.closed,
      released = release.retain(),
      failed = callbacks.failed,
    })
    child = watcher
    launch(io, function(pid)
      watcher.attach(pid)
      attached = true
    end)
    watcher.poll()
    return true
  end

  local function dispose()
    cleanup()
    local ok, err = pcall(function()
      if child then
        child.terminate(true)
        child.close()
      end
    end)
    io.dispose()
    release.close()
    if not ok then
      error(err, 0)
    end
  end

  local function terminate(force)
    if not attached then
      dispose()
      io.exited()
      return true
    end
    return assert(child).terminate(force)
  end

  return {
    start = start,
    observe = function(done)
      done(assert(child).poll())
    end,
    cleanup_ms = validate.REAP_MS,
    delivery_delay_ns = io.delivery_delay_ns,
    write = io.write,
    flush = io.flush,
    writable = io.writable,
    close_stdin = function()
      error(validate.error("unsupported_control", "PTY stdin cannot be closed portably"), 0)
    end,
    resize = resize,
    interrupt = function()
      return io.write("\3")
    end,
    stop = function()
      return terminate(false)
    end,
    kill = function()
      return terminate(true)
    end,
    dispose = dispose,
  }
end

return M
