#!/usr/bin/env tarantool

local t = require('luatest')
local g = t.group('event_loop')

local utils = require('test.utils')

local unconfigured = t.group('event_loop_unconfigured')

-- A subprocess without box.cfg{} verifies that the watcher fiber does not
-- block the process exit.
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
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(#observations, 0)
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
            'tnt_ev_loop_iterations_total',
            'tnt_ev_loop_slow_iterations_total',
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
        t.assert_equals(by_name['tnt_ev_loop_iterations_total'].help,
                        'Number of measured event loop iterations')
        t.assert_equals(by_name['tnt_ev_loop_slow_iterations_total'].help,
                        'Number of event loop iterations above the threshold')
        t.assert_equals(by_name['tnt_ev_loop_time_max'].help,
                        'Max event loop time over the last collection interval (ms)')
    end)
end

g.test_aggregation = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{ev_loop_threshold = 1e-9}
        local first = metrics.collect{invoke_callbacks = true}
        local iterations_1 = utils.find_metric('tnt_ev_loop_iterations_total', first)[1].value
        local slow_1 = utils.find_metric('tnt_ev_loop_slow_iterations_total', first)[1].value

        fiber.sleep(0.5)

        local second = metrics.collect{invoke_callbacks = true}
        local iterations_2 = utils.find_metric('tnt_ev_loop_iterations_total', second)[1].value
        local slow_2 = utils.find_metric('tnt_ev_loop_slow_iterations_total', second)[1].value
        local max_2 = utils.find_metric('tnt_ev_loop_time_max', second)[1].value

        t.assert_ge(iterations_2, iterations_1 + 3)
        t.assert_ge(slow_2, slow_1 + 1)
        t.assert_gt(max_2, 0)

        metrics.cfg{ev_loop_threshold = math.huge}
        fiber.sleep(0.25)

        local third = metrics.collect{invoke_callbacks = true}
        local iterations_3 = utils.find_metric('tnt_ev_loop_iterations_total', third)[1].value
        local slow_3 = utils.find_metric('tnt_ev_loop_slow_iterations_total', third)[1].value

        t.assert_ge(iterations_3, iterations_2)
        t.assert_equals(slow_3, slow_2)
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
