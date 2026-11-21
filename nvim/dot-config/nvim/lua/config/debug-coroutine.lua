-- TEMPORARY (Claude, 2026-11-18): find which plugin raises
-- "Lua callback: cannot resume dead coroutine".
-- Wraps coroutine.wrap so that calling a finished one logs where it was created and
-- who called it again, to ~/.local/state/nvim/coroutine-debug.log. Behaviour is otherwise
-- unchanged (the error is still raised). Remove this file and its require in init.lua
-- once the culprit is known.
local log = vim.fn.stdpath("state") .. "/coroutine-debug.log"
local orig_wrap = coroutine.wrap
local unpack = table.unpack or unpack

coroutine.wrap = function(fn)
  local created = debug.traceback("", 2)
  local co = coroutine.create(fn)
  return function(...)
    if coroutine.status(co) == "dead" then
      local f = io.open(log, "a")
      if f then
        f:write(("== %s pid %d: dead coroutine.wrap called\n-- created at:%s\n-- called from:%s\n\n"):format(
          os.date("%F %T"), vim.fn.getpid(), created, debug.traceback("", 2)))
        f:close()
      end
    end
    local r = { coroutine.resume(co, ...) }
    if not r[1] then
      error(r[2], 0)
    end
    return unpack(r, 2, table.maxn(r))
  end
end

return { orig_wrap = orig_wrap }
