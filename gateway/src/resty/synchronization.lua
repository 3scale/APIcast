--- resty.synchronization
-- module to de-duplicate work
-- @classmod resty.synchronization

local semaphore = require "ngx.semaphore"
local safe_task = require('resty.concurrent.safe_task_executor')
local GC = require('apicast.gc')

local rawset = rawset
local setmetatable = setmetatable

local _M = {
  _VERSION = '0.1'
}
local mt = {
  __index = _M
}
--- initialize new synchronization table
-- @tparam int size how many resources for each key
function _M.new(size)
  local semaphore_mt = {
    -- Active holders and waiters retain their semaphore; idle keys need not
    -- stay cached forever, nor be explicitly detached from queued waiters.
    __mode = 'v',
    __index = function(t, k)
      local sema = semaphore.new(size or 1)
      sema.name = k
      rawset(t, k, sema)
      return sema
    end
  }

  local semaphores = setmetatable({}, semaphore_mt)
  return setmetatable({ semaphores = semaphores }, mt)
end

--- get semaphore for given key
-- @tparam string key key for the semaphore
-- @treturn resty.semaphore semaphore instance
-- @treturn string key
function _M:acquire(key)
  local semaphores = self.semaphores
  if not semaphores then
    return nil, 'not initialized'
  end
  return semaphores[key], key
end

--- release semaphore
-- to clean up unused semaphores
-- @tparam string key key for the semaphore
function _M:release(key)
  local semaphores = self.semaphores
  if not semaphores then
    return nil, 'not initialized'
  end
  semaphores[key] = nil
end

local function complete(guard)
  local state = guard.state
  if state.finished then return end

  state.finished = true
  guard.semaphore:post()
  guard.completion:post()
end

local guard_mt = { __gc = complete }

local function execute(premature, guard, task, ...)
  local state = guard.state

  if premature then
    state.err = 'worker exiting'
  else
    state.ok, state.result, state.err = task:execute(...)
  end

  complete(guard)
  if not premature then
    -- Flush posted semaphore events, as resty.concurrent.event:set() does.
    ngx.sleep(0)
  end
end

local function schedule(sema, completion, state, callback, ...)
  -- The timer arguments own this guard even if nginx drops the timer before
  -- entering execute (for example, when the running-timer limit is reached).
  -- Keeping it in this scope prevents the waiting caller from rooting it.
  local guard = GC.set_metatable_gc({
    semaphore = sema,
    completion = completion,
    state = state
  }, guard_mt)
  local ok, scheduled, err = pcall(
    ngx.timer.at, 0, execute, guard, safe_task.new(callback), ...)
  if not ok or not scheduled then
    complete(guard)
    return nil, ok and err or scheduled
  end

  return true
end

--- Run a callback in a worker-owned timer, serialized on the given key.
-- Cancelling the caller does not cancel the callback. The callback must use
-- APIs available in timer context, just like a background configuration refresh.
-- @tparam string key key for the semaphore
-- @tparam int timeout timeout for acquiring the lock, not executing the callback
-- @tparam function callback function to execute if the lock is acquired
-- @param ...: the variable number of arguments that are going to be send to the callback function.
function _M:run(key, timeout, callback, ...)
  local sema, err = self:acquire(key)
  if err ~= key then
    ngx.log(ngx.WARN, 'failed to acquire lock on key: ', key, ' error: ', err)
    return false
  end

  local lock_acquired, acquire_err = sema:wait(timeout)
  if not lock_acquired and acquire_err == 'timeout' then
    -- The original caller may also be gone when a timer terminates. Reap any
    -- discarded guards before reporting contention; live owners stay rooted.
    collectgarbage('collect')
    lock_acquired, acquire_err = sema:wait(0)
  end
  if not lock_acquired then
    ngx.log(ngx.WARN, 'failed to acquire lock on key: ', key, ' error: ', acquire_err)
    return false
  end

  local completion, completion_err = semaphore.new()
  if not completion then
    sema:post()
    return false, nil, completion_err
  end

  local state = { ok = false, err = 'synchronized task terminated before returning' }
  local scheduled, schedule_err = schedule(sema, completion, state, callback, ...)
  if not scheduled then
    return false, nil, schedule_err
  end

  -- There is no yield between taking the token and transferring it to the
  -- timer. A cancelled waiter can therefore never strand an owned token.
  local wait_timeout = timeout > 0 and timeout or 1
  while not state.finished do
    local completed, wait_err = completion:wait(wait_timeout)
    if not completed then
      if wait_err ~= 'timeout' then
        return false, nil, wait_err
      end
      -- A non-local exit can discard the timer's stack without returning
      -- through pcall. Its guard is collectible; a live task still roots it.
      collectgarbage('collect')
    end
  end

  return state.ok, state.result, state.err
end

return _M
