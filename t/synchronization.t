use lib 't';
use Test::APIcast 'no_plan';

repeat_each(1);
run_tests();

__DATA__

=== TEST 1: a killed caller preserves running work and queued waiters retain exclusion
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
--- config
  location = /t {
    content_by_lua_block {
      local semaphore = require('ngx.semaphore')
      local lock = require('resty.synchronization').new(2)
      local active = 0

      local function holder(entered, finish)
        return ngx.thread.spawn(function()
          return lock:run('same-key', 1, function()
            active = active + 1
            assert(active <= 2, 'too many live holders')
            entered:post()
            assert(finish:wait(5))
            active = active - 1
          end)
        end)
      end

      local function joined(thread)
        local ok, ran, _, err = ngx.thread.wait(thread)
        assert(ok, ran)
        assert(ran, err)
      end

      local survivor_entered, survivor_finish = semaphore.new(), semaphore.new()
      local survivor = holder(survivor_entered, survivor_finish)
      assert(survivor_entered:wait(1))
      local owner_entered, owner_finish = semaphore.new(), semaphore.new()
      local owner = holder(owner_entered, owner_finish)
      assert(owner_entered:wait(1))

      -- spawn runs the new thread until its first yield, so this waiter is
      -- already blocked in run before its predecessor's caller is killed.
      local first_entered, first_finish = semaphore.new(), semaphore.new()
      local first = holder(first_entered, first_finish)
      assert(ngx.thread.kill(owner))
      local early = false
      assert(lock:run('same-key', 0.02, function() early = true end) == false)
      assert(not early and active == 2, 'caller termination unlocked live work')
      owner_finish:post()
      assert(first_entered:wait(1), 'queued waiter did not follow completed work')
      assert(active == 2)

      local second_entered, second_finish = semaphore.new(), semaphore.new()
      local second = holder(second_entered, second_finish)
      first_finish:post()
      joined(first)
      assert(second_entered:wait(1), 'second queued waiter did not acquire')

      -- Completing the first waiter must not detach the semaphore still used
      -- by the survivor and the second waiter, allowing a newcomer to fork it.
      local called = false
      local ran = lock:run('same-key', 0.02, function() called = true end)
      assert(ran == false and not called, 'newcomer bypassed two live holders')
      assert(active == 2)

      second_finish:post()
      survivor_finish:post()
      joined(second)
      joined(survivor)
      assert(active == 0)

      local ok, values, err = lock:run('same-key', 1, function(a, b)
        return a, b
      end, 'recovered', 42)
      assert(ok and not err)
      assert(values[1] == 'recovered' and values[2] == 42)
      ngx.say('recovered without overlapping holders')
    }
  }
--- request
GET /t
--- response_body
recovered without overlapping holders
--- timeout: 10s
--- no_error_log
[error]


=== TEST 2: waiter timeouts and waiter termination do not release a live owner
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
--- config
  location = /t {
    content_by_lua_block {
      local semaphore = require('ngx.semaphore')
      local lock = require('resty.synchronization').new()
      local entered, finish = semaphore.new(), semaphore.new()
      local owner = ngx.thread.spawn(function()
        return lock:run('held', 1, function()
          entered:post()
          assert(finish:wait(5))
          return 'owner completed'
        end)
      end)
      assert(entered:wait(1))

      local calls = 0
      local function unexpected() calls = calls + 1 end
      local waiter = ngx.thread.spawn(function()
        return lock:run('held', 1, unexpected)
      end)
      assert(ngx.thread.kill(waiter))

      -- The owner remains alive across multiple complete waiter deadlines.
      for _ = 1, 3 do
        assert(lock:run('held', 0.02, unexpected) == false)
      end
      assert(calls == 0, 'a waiter unlocked the live owner')
      assert(coroutine.status(owner) ~= 'dead')

      local ok, values = lock:run('independent', 0.02, function()
        return 'different key'
      end)
      assert(ok and values[1] == 'different key')
      assert(lock:run('held', 0.02, unexpected) == false)
      assert(calls == 0)

      finish:post()
      local joined, ran, result = ngx.thread.wait(owner)
      assert(joined and ran and result[1] == 'owner completed')
      assert(lock:run('held', 1, function() return 'next' end))
      ngx.say('live owner preserved; different key independent')
    }
  }
--- request
GET /t
--- response_body
live owner preserved; different key independent
--- timeout: 10s
--- no_error_log
[error]


=== TEST 3: client disconnects preserve running rewrite and content work until completion
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
  init_worker_by_lua_block {
    local semaphore = require('ngx.semaphore')
    local state = {
      lock = require('resty.synchronization').new(),
      entered = semaphore.new(),
      finished = semaphore.new(),
      blocked = semaphore.new(),
      completed = 0,
    }
    function state.hold()
      state.lock:run('disconnected', 1, function()
        state.entered:post()
        assert(state.blocked:wait(5))
        state.completed = state.completed + 1
      end)
    end
    package.loaded.synchronization_test = state
  }
--- config
  location = /rewrite-owner {
    lua_check_client_abort on;
    rewrite_by_lua_block {
      require('synchronization_test').hold()
    }
    content_by_lua_block {
      ngx.say('owner unexpectedly resumed')
    }
    log_by_lua_block {
      require('synchronization_test').finished:post()
    }
  }
  location = /content-owner {
    lua_check_client_abort on;
    content_by_lua_block {
      require('synchronization_test').hold()
      ngx.say('owner unexpectedly resumed')
    }
    log_by_lua_block {
      require('synchronization_test').finished:post()
    }
  }
  location = /t {
    content_by_lua_block {
      local state = require('synchronization_test')
      for _, path in ipairs({ '/rewrite-owner', '/content-owner' }) do
        local client = ngx.socket.tcp()
        client:settimeout(1000)
        assert(client:connect('127.0.0.1', ngx.var.server_port))
        assert(client:send('GET ' .. path .. ' HTTP/1.1\r\n'
          .. 'Host: localhost\r\nConnection: close\r\n\r\n'))
        assert(state.entered:wait(1), 'owner did not enter its callback')
        assert(client:close())
        -- Log-phase completion confirms the caller has terminated, while its
        -- callback must remain alive and retain the lock until released.
        assert(state.finished:wait(1), 'client disconnect did not finish caller')
        local early = false
        assert(state.lock:run('disconnected', 0.02, function()
          early = true
        end) == false)
        assert(not early, 'client disconnect unlocked a running callback')
        local completed = state.completed
        state.blocked:post()
        local ok, values = state.lock:run('disconnected', 1, function()
          return 'recovered'
        end)
        assert(ok and values[1] == 'recovered', path .. ' orphaned its lock')
        assert(state.completed == completed + 1, 'disconnected work was cancelled')
        ngx.say(path, ': recovered')
      end
      -- Synchronization must not consume the request's one on_abort slot.
      assert(ngx.on_abort(function() end))
    }
    lua_check_client_abort on;
  }
--- request
GET /t
--- response_body
/rewrite-owner: recovered
/content-owner: recovered
--- timeout: 10s
--- no_error_log
[error]


=== TEST 4: ngx.exit in a callback reports failure and a subsequent request reuses its key
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
  init_worker_by_lua_block {
    package.loaded.synchronization_test = require('resty.synchronization').new()
  }
--- config
  location = /exit {
    content_by_lua_block {
      local ran, result, err = require('synchronization_test'):run('exited', 1, function()
        ngx.exit(204)
      end)
      assert(ran == false and result == nil and type(err) == 'string')
      ngx.say('exit failed safely')
    }
  }
  location = /t {
    content_by_lua_block {
      local ok, values = require('synchronization_test'):run('exited', 1, function()
        return 'exit recovered'
      end)
      assert(ok and values[1] == 'exit recovered')
      ngx.say(values[1])
    }
  }
--- pipelined_requests eval
[ 'GET /exit', 'GET /t' ]
--- response_body eval
[ "exit failed safely\n", "exit recovered\n" ]
--- timeout: 10s
--- no_error_log
[error]


=== TEST 5: ordinary Lua errors and request-only API errors release their key
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
--- config
  location = /t {
    content_by_lua_block {
      local lock = require('resty.synchronization').new()
      local callbacks = {
        function() error('ordinary callback failure') end,
        function() ngx.exec('/redirect-target') end,
      }
      for _, callback in ipairs(callbacks) do
        local ran, result, err = lock:run('failed', 1, callback)
        assert(ran == false and result == nil and type(err) == 'string')
        local ok, values = lock:run('failed', 1, function()
          return 'error recovered'
        end)
        assert(ok and values[1] == 'error recovered')
        ngx.say(values[1])
      end
    }
  }
  location = /redirect-target {
    internal;
    return 500;
  }
--- request
GET /t
--- response_body
error recovered
error recovered
--- timeout: 10s
--- no_error_log
[error]


=== TEST 6: failure to schedule callback work returns failure and preserves key reuse
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
  lua_max_pending_timers 1;
--- config
  location = /t {
    content_by_lua_block {
      local lock = require('resty.synchronization').new()
      local available = require('ngx.semaphore').new()
      local called = false
      -- Occupy the only pending-timer slot. No yielding API runs between
      -- scheduling this timer and run's scheduling attempt, so saturation
      -- does not depend on winning a race against its deadline.
      assert(ngx.timer.at(0.05, function() available:post() end))
      local ran, result, err = lock:run('unscheduled', 1, function()
        called = true
      end)
      assert(ran == false and result == nil and type(err) == 'string')
      assert(not called, 'unscheduled callback executed')
      assert(available:wait(1))
      local ok, values = lock:run('unscheduled', 1, function()
        return 'scheduling recovered'
      end)
      assert(ok and values[1] == 'scheduling recovered')
      ngx.say(values[1])
    }
  }
--- request
GET /t
--- response_body
scheduling recovered
--- timeout: 10s
--- no_error_log
[error]


=== TEST 7: rejection at the running-timer limit releases the key without executing its callback
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
  lua_max_running_timers 1;
--- config
  location = /t {
    content_by_lua_block {
      local semaphore = require('ngx.semaphore')
      local lock = require('resty.synchronization').new()
      local entered, finish, finished = semaphore.new(), semaphore.new(), semaphore.new()
      assert(ngx.timer.at(0, function()
        entered:post()
        assert(finish:wait(5))
        finished:post()
      end))
      -- Waiting for the callback, rather than merely scheduling it, ensures
      -- the sole running-timer slot is occupied before run submits its work.
      assert(entered:wait(1))
      local called = false
      local ran, result, err = lock:run('rejected', 0.05, function()
        called = true
      end)
      assert(ran == false and result == nil and type(err) == 'string')
      assert(not called, 'rejected timer executed its callback')

      finish:post()
      assert(finished:wait(1))
      local ok, values = lock:run('rejected', 1, function()
        return 'running capacity recovered'
      end)
      assert(ok and values[1] == 'running capacity recovered')
      ngx.say(values[1])
    }
  }
--- request
GET /t
--- response_body
running capacity recovered
--- timeout: 10s
--- error_log
1 lua_max_running_timers are not enough
--- no_error_log
[error]


=== TEST 8: a new caller recovers after the original request disconnects and its callback exits
--- http_config
  lua_package_path "$TEST_NGINX_LUA_PATH";
  init_worker_by_lua_block {
    local semaphore = require('ngx.semaphore')
    package.loaded.synchronization_test = {
      lock = require('resty.synchronization').new(),
      entered = semaphore.new(),
      request_finished = semaphore.new(),
      finish = semaphore.new(),
    }
  }
--- config
  location = /owner {
    lua_check_client_abort on;
    content_by_lua_block {
      local state = require('synchronization_test')
      state.lock:run('abandoned', 0.05, function()
        state.entered:post()
        assert(state.finish:wait(5))
        ngx.exit(204)
      end)
    }
    log_by_lua_block {
      require('synchronization_test').request_finished:post()
    }
  }
  location = /t {
    content_by_lua_block {
      local state = require('synchronization_test')
      assert(ngx.timer.running_count() == 0, 'unexpected background timer')
      -- Recovery must be performed by synchronization, not incidental GC in
      -- the driver after the discarded timer and its requester have vanished.
      collectgarbage('stop')
      local succeeded, failure = pcall(function()
        local client = ngx.socket.tcp()
        client:settimeout(1000)
        assert(client:connect('127.0.0.1', ngx.var.server_port))
        assert(client:send('GET /owner HTTP/1.1\r\n'
          .. 'Host: localhost\r\nConnection: close\r\n\r\n'))
        assert(state.entered:wait(1))
        assert(client:close())
        assert(state.request_finished:wait(1), 'original requester is still alive')

        state.finish:post()
        local deadline = ngx.now() + 1
        while ngx.timer.running_count() ~= 0 do
          assert(ngx.now() < deadline, 'abandoned callback did not exit')
          ngx.sleep(0.001)
        end
        local ok, values = state.lock:run('abandoned', 0.05, function()
          return 'abandoned key recovered'
        end)
        assert(ok and values[1] == 'abandoned key recovered')
      end)
      collectgarbage('restart')
      assert(succeeded, failure)
      ngx.say('abandoned key recovered')
    }
  }
--- request
GET /t
--- response_body
abandoned key recovered
--- timeout: 10s
--- no_error_log
[error]
