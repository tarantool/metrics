#!/usr/bin/env tarantool

local t = require('luatest')
local g = t.group('event_loop')

local utils = require('test.utils')

local unconfigured = t.group('event_loop_unconfigured')

-- A subprocess without box.cfg{} verifies that the watcher fiber does not
-- block the process exit and that collections do not increment the
-- aggregate counters.
unconfigured.test_no_watcher_before_box_cfg = function()
    local popen = require('popen')
    local builtin = debug.getinfo(require('metrics').collect).source
        :match('^@builtin') ~= nil
    local script = string.format([[
        local t = require('luatest')
        local rock_utils = require('test.rock_utils')
        if %s then
            rock_utils.remove_override('metrics')
            rock_utils.assert_builtin('metrics')
        else
            rock_utils.assert_nonbuiltin('metrics')
        end
        local metrics = require('metrics')
        t.assert_type(box.cfg, 'function')
        metrics.cfg{include = {'event_loop'}}
        local function counter_value(name, observations)
            for _, o in ipairs(observations) do
                if o.metric_name == name then
                    return o.value
                end
            end
            error('metric not found: ' .. name)
        end
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(#observations, 0)
        t.assert_equals(counter_value('tnt_ev_loop_samples_total', observations), 0)
        t.assert_equals(counter_value('tnt_ev_loop_slow_samples_total', observations), 0)
        observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(counter_value('tnt_ev_loop_samples_total', observations), 0)
    ]], tostring(builtin))
    local env = os.environ()
    env.LUA_PATH = utils.LUA_PATH or env.LUA_PATH
    local process = assert(popen.new({arg[-1], '-e', script}, {
        env = env, stdin = popen.opts.DEVNULL, stderr = popen.opts.PIPE,
    }))
    local ok, status, output = pcall(function()
        local chunks = {}
        repeat
            local chunk = assert(process:read({stderr = true, timeout = 30}))
            table.insert(chunks, chunk)
        until chunk == ''
        return assert(process:wait({timeout = 30})), table.concat(chunks)
    end)
    process:close()
    t.assert(ok, status)
    t.assert_equals(status.exit_code, 0, output)
end

g.before_all(utils.create_server)

g.after_all(utils.drop_server)

g.before_each(function(cg)
    cg.server:exec(function()
        require('metrics').clear()
        require('metrics').cfg{
            include = {'event_loop'},
            exclude = {},
            labels = {},
            ev_loop_threshold = 200,
        }
    end)
end)

g.test_metrics = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        local observations = metrics.collect{invoke_callbacks = true}

        local names = {
            'tnt_ev_loop_time',
            'tnt_ev_loop_prolog_time',
            'tnt_ev_loop_epilog_time',
            'tnt_ev_loop_samples_total',
            'tnt_ev_loop_slow_samples_total',
            'tnt_ev_loop_time_max',
        }
        for _, name in ipairs(names) do
            local obs = utils.find_metric(name, observations)
            t.assert_not_equals(obs, nil, ("metric %q found"):format(name))
            t.assert_type(obs[1].value, 'number')
            t.assert_ge(obs[1].value, 0)
        end

        local by_name = {}
        for _, collector in pairs(metrics.collectors()) do
            by_name[collector.name] = collector
        end
        t.assert_equals(by_name['tnt_ev_loop_time'].help,
                        'Event loop time (ms)')
        t.assert_equals(by_name['tnt_ev_loop_prolog_time'].help,
                        'Event loop prolog time (ms)')
        t.assert_equals(by_name['tnt_ev_loop_epilog_time'].help,
                        'Event loop epilog time (ms)')
        t.assert_equals(by_name['tnt_ev_loop_samples_total'].help,
                        'Number of event loop watcher samples')
        t.assert_equals(by_name['tnt_ev_loop_slow_samples_total'].help,
                        'Number of watcher wakeups delayed above the threshold')
        t.assert_equals(by_name['tnt_ev_loop_time_max'].help,
                        'Max watcher wakeup delay over the last collection interval (ms)')
    end)
end

g.test_aggregation = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{ev_loop_threshold = 1e-9}
        local first = metrics.collect{invoke_callbacks = true}
        local samples_1 = utils.find_metric('tnt_ev_loop_samples_total', first)[1].value
        local slow_1 = utils.find_metric('tnt_ev_loop_slow_samples_total', first)[1].value

        fiber.sleep(0.5)

        local second = metrics.collect{invoke_callbacks = true}
        local samples_2 = utils.find_metric('tnt_ev_loop_samples_total', second)[1].value
        local slow_2 = utils.find_metric('tnt_ev_loop_slow_samples_total', second)[1].value
        local max_2 = utils.find_metric('tnt_ev_loop_time_max', second)[1].value

        t.assert_ge(samples_2, samples_1 + 3)
        t.assert_ge(slow_2, slow_1 + 1)
        t.assert_gt(max_2, 0)

        metrics.cfg{ev_loop_threshold = math.huge}
        fiber.sleep(0.25)

        local third = metrics.collect{invoke_callbacks = true}
        local samples_3 = utils.find_metric('tnt_ev_loop_samples_total', third)[1].value
        local slow_3 = utils.find_metric('tnt_ev_loop_slow_samples_total', third)[1].value

        t.assert_ge(samples_3, samples_2)
        t.assert_equals(slow_3, slow_2)
    end)
end

g.test_slow_wakeup = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{ev_loop_threshold = 200}
        local first = metrics.collect{invoke_callbacks = true}
        local slow_before = utils.find_metric('tnt_ev_loop_slow_samples_total', first)[1].value

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        local second = metrics.collect{invoke_callbacks = true}
        local slow_after = utils.find_metric('tnt_ev_loop_slow_samples_total', second)[1].value
        local max_after = utils.find_metric('tnt_ev_loop_time_max', second)[1].value

        t.assert_gt(slow_after, slow_before)
        t.assert_ge(max_after, 200)
    end)
end

g.test_peak_snapshot = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{ev_loop_threshold = 200}
        metrics.collect{invoke_callbacks = true}

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        metrics.invoke_callbacks()
        metrics.invoke_callbacks()

        local observations = metrics.collect()
        local peak = utils.find_metric('tnt_ev_loop_time_max', observations)[1].value
        t.assert_ge(peak, 200)

        observations = metrics.collect()
        peak = utils.find_metric('tnt_ev_loop_time_max', observations)[1].value
        t.assert_lt(peak, 200)
    end)
end

g.test_repeated_stalls = function(cg)
    cg.server:exec(function()
        local fiber, clock = require('fiber'), require('clock')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        local function metric(name, observations)
            return utils.find_metric(name, observations)[1].value
        end

        metrics.cfg{include = {'event_loop'}, ev_loop_threshold = 200}
        local first = metrics.collect{invoke_callbacks = true}
        local prev_slow = metric('tnt_ev_loop_slow_samples_total', first)

        for i = 1, 3 do
            fiber.sleep(0.03)
            local start = clock.monotonic()
            while clock.monotonic() - start < 0.35 do end
            fiber.sleep(0)
            fiber.sleep(0.24)

            local obs = metrics.collect{invoke_callbacks = true}
            local slow = metric('tnt_ev_loop_slow_samples_total', obs)
            local max = metric('tnt_ev_loop_time_max', obs)

            t.assert_gt(slow, prev_slow, ('stall %d counted as slow'):format(i))
            t.assert_ge(max, 200, ('stall %d reflected in max'):format(i))

            prev_slow = slow
        end
    end)
end

g.test_peak_survives_aborted_collect = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local event_loop = require('metrics.tarantool.event_loop')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{include = {'event_loop'}, ev_loop_threshold = 200}
        metrics.collect{invoke_callbacks = true}

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        -- Emulate a scrape where the event_loop callback ran and then a
        -- later callback raised an error before observations were collected.
        event_loop.update()

        local observations = metrics.collect{invoke_callbacks = true}
        local peak = utils.find_metric('tnt_ev_loop_time_max', observations)[1].value
        t.assert_ge(peak, 200)
    end)
end

g.test_snapshot_consistency = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local event_loop = require('metrics.tarantool.event_loop')
        local utils = require('test.utils') -- luacheck: ignore 431

        local function metric(name, observations)
            return utils.find_metric(name, observations)[1].value
        end

        metrics.cfg{include = {'event_loop'}, ev_loop_threshold = 200}
        local first = metrics.collect{invoke_callbacks = true}
        local samples_before = metric('tnt_ev_loop_samples_total', first)
        local slow_before = metric('tnt_ev_loop_slow_samples_total', first)

        event_loop.update()

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        local second = metrics.collect()
        local samples_after = metric('tnt_ev_loop_samples_total', second)
        local slow_after = metric('tnt_ev_loop_slow_samples_total', second)
        local max_after = metric('tnt_ev_loop_time_max', second)

        t.assert_gt(samples_after, samples_before)
        t.assert_gt(slow_after, slow_before)
        t.assert_ge(max_after, 200)

        local third = metrics.collect()
        t.assert_equals(metric('tnt_ev_loop_samples_total', third), samples_after)
        t.assert_equals(metric('tnt_ev_loop_slow_samples_total', third), slow_after)
        t.assert_lt(metric('tnt_ev_loop_time_max', third), 200)
    end)
end

g.test_stale_peak_collector = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{include = {'event_loop'}, ev_loop_threshold = 200}
        metrics.collect{invoke_callbacks = true}

        local old_peak
        for _, collector in pairs(metrics.collectors()) do
            if collector.name == 'tnt_ev_loop_time_max' then
                old_peak = collector
            end
        end
        t.assert_not_equals(old_peak, nil)

        metrics.clear()
        metrics.cfg{include = {'event_loop'}}
        metrics.collect{invoke_callbacks = true}

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        t.assert_equals(#old_peak:collect(), 0)

        local observations = metrics.collect()
        local peak = utils.find_metric('tnt_ev_loop_time_max', observations)[1].value
        t.assert_ge(peak, 200)
    end)
end

g.test_no_early_sample = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{include = {'event_loop'}, ev_loop_threshold = 200}
        local first = metrics.collect{invoke_callbacks = true}
        local samples_before = utils.find_metric('tnt_ev_loop_samples_total',
            first)[1].value

        local started = clock.monotonic()
        fiber.sleep(0.05)

        local second = metrics.collect{invoke_callbacks = true}
        local samples_after = utils.find_metric('tnt_ev_loop_samples_total',
            second)[1].value

        t.skip_if(clock.monotonic() - started >= 0.1,
            'the test fiber overslept the sampling interval')
        t.assert_equals(samples_after, samples_before)
    end)
end

g.test_stale_callback_after_clear = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local event_loop = require('metrics.tarantool.event_loop')

        local update = event_loop.update
        metrics.cfg{include = {'event_loop'}}
        metrics.clear()

        -- Emulate an older registry traversal that invokes the event_loop
        -- callback after metrics.clear() has already reset the registry.
        update()
        fiber.sleep(0.1)

        local watcher_count = 0
        for _, f in pairs(fiber.info()) do
            if f.name == 'metrics_ev_loop_watcher' then
                watcher_count = watcher_count + 1
            end
        end
        t.assert_equals(watcher_count, 0)
        t.assert_equals(#metrics.collect(), 0)
    end)
end

g.test_clear_during_update = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')

        local function watcher_count()
            local count = 0
            for _, f in pairs(fiber.info()) do
                if f.name == 'metrics_ev_loop_watcher' then
                    count = count + 1
                end
            end
            return count
        end

        local done = false
        fiber.create(function()
            metrics.collect{invoke_callbacks = true}
            done = true
        end)

        metrics.clear()
        fiber.sleep(0.1)

        t.assert(done)
        t.assert_equals(watcher_count(), 0)
        t.assert_equals(#metrics.collect(), 0)
    end)
end

g.test_stop_resets_max = function(cg)
    cg.server:exec(function()
        local clock = require('clock')
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{ev_loop_threshold = 200}
        local first = metrics.collect{invoke_callbacks = true}
        local samples_before = utils.find_metric('tnt_ev_loop_samples_total', first)[1].value

        local start = clock.monotonic()
        while clock.monotonic() - start < 0.4 do end
        fiber.sleep(0.25)

        metrics.cfg{include = {'info'}}
        metrics.cfg{include = {'event_loop'}}

        local second = metrics.collect{invoke_callbacks = true}
        local max_after = utils.find_metric('tnt_ev_loop_time_max', second)[1].value
        local samples_after = utils.find_metric('tnt_ev_loop_samples_total', second)[1].value

        t.assert_lt(max_after, 200)
        t.assert_ge(samples_after, samples_before)
    end)
end

g.test_watcher_lifecycle = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')

        local function watcher_count()
            local count = 0
            for _, f in pairs(fiber.info()) do
                if f.name == 'metrics_ev_loop_watcher' then
                    count = count + 1
                end
            end
            return count
        end

        metrics.collect{invoke_callbacks = true}
        t.assert_equals(watcher_count(), 1)

        metrics.clear()
        fiber.sleep(0.15)
        t.assert_equals(watcher_count(), 0)

        metrics.cfg{include = {'event_loop'}}
        metrics.collect{invoke_callbacks = true}
        t.assert_equals(watcher_count(), 1)

        metrics.cfg{include = {'info'}}
        fiber.sleep(0.15)
        t.assert_equals(watcher_count(), 0)
    end)
end
