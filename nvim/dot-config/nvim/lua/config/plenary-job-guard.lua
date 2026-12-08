-- Guard plenary.job's stdout/stderr readers (Claude, 2026-12-08).
--
-- plenary reads a job's output through a coroutine.wrap that finishes once the job
-- shuts down. If the pipe still delivers data or EOF after that, libuv resumes the
-- dead coroutine and every callback raises "cannot resume dead coroutine". Seen with
-- mcphub.nvim's mcp-hub server job: when the hub exited the pipe fired millions of
-- callbacks and neovim locked up.
--
-- This wraps each reader: after it has finished or failed, output is discarded and
-- the pipe is stopped at EOF/error, so nothing loops and nothing raises.
local ok, Job = pcall(require, "plenary.job")
if not ok or Job._reader_guarded then
  return
end
Job._reader_guarded = true

local function guard(job, key, pipe)
  local reader = job[key]
  if type(reader) ~= "function" or not pipe then
    return
  end
  local done = false
  local function safe(err, data, is_complete)
    if done then
      if data == nil and not pipe:is_closing() then
        pcall(pipe.read_stop, pipe)
      end
      return
    end
    local okr, e = pcall(reader, err, data, is_complete)
    if not okr then
      done = true
      if not tostring(e):find("dead coroutine", 1, true) then
        vim.schedule(function()
          vim.notify("plenary job output reader failed: " .. tostring(e), vim.log.levels.WARN)
        end)
      end
    elseif is_complete then
      done = true
    end
  end
  job[key] = safe
  pcall(pipe.read_stop, pipe)
  pipe:read_start(safe)
end

local orig_execute = Job._execute
function Job:_execute()
  local r = orig_execute(self)
  if self.enable_handlers then
    guard(self, "_stdout_reader", self.stdout)
    guard(self, "_stderr_reader", self.stderr)
  end
  return r
end
