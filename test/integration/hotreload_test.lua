require('strict').on()

local t = require('luatest')
local g = t.group('hotreload')

local utils = require('test.utils')

g.before_all(function(cg)
    utils.create_server(cg)
    cg.server:exec(function()
        local function package_reload()
            for k, _ in pairs(package.loaded) do
                if k:find('metrics') ~= nil then
                    package.loaded[k] = nil
                end
            end

            return require('metrics')
        end

        rawset(_G, 'package_reload', package_reload)
    end)
end)

g.after_all(utils.drop_server)

g.test_reload = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')

        local http_requests_total_counter = metrics.counter('http_requests_total')
        http_requests_total_counter:inc(1, {method = 'GET'})

        local http_requests_latency = metrics.summary(
            'http_requests_latency', 'HTTP requests total',
            {[0.5]=0.01, [0.9]=0.01, [0.99]=0.01}
        )
        http_requests_latency:observe(10)

        metrics.enable_default_metrics()

        metrics = rawget(_G, 'package_reload')()

        metrics.enable_default_metrics()
    end)
end

g.test_cartridge_hotreload_preserves_cfg_state = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        local cfg_before_hotreload = metrics.cfg{include = {'operations'}}
        local obs_before_hotreload = metrics.collect{invoke_callbacks = true}

        metrics = rawget(_G, 'package_reload')()

        local cfg_after_hotreload = metrics.cfg
        box.space._space:select(nil, {limit = 1})
        local obs_after_hotreload = metrics.collect{invoke_callbacks = true}

        t.assert_equals(cfg_before_hotreload, cfg_after_hotreload,
            "cfg values are preserved")

        local op_before = utils.find_obs('tnt_stats_op_total', {operation = 'select'},
            obs_before_hotreload, t.assert_covers)
        local op_after = utils.find_obs('tnt_stats_op_total', {operation = 'select'},
            obs_after_hotreload, t.assert_covers)
        t.assert_gt(op_after.value, op_before.value, "metric callbacks enabled by cfg stay enabled")
    end)
end

g.test_hotreload_preserves_ssl_source = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        metrics.clear()
        local state = {files = {}, success = true, last_check = 100}
        require('metrics.tarantool.ssl').set_source(function() return state end, 'i-001')
        metrics.cfg{include = {'ssl'}}
        t.assert_equals(#metrics.collect{invoke_callbacks = true}, 2)

        metrics = rawget(_G, 'package_reload')()
        metrics.cfg{include = 'none'}
        t.assert_equals(metrics.collect(), {})

        state = {files = {}, success = true, last_check = 101}
        metrics.cfg{include = {'ssl'}}
        local observations = metrics.collect{invoke_callbacks = true}
        local timestamp = utils.find_obs('tnt_ssl_certificate_checker_last_check_timestamp_seconds',
                                         {cert_consumer = 'i-001'}, observations)
        t.assert_equals(timestamp.value, 101)
        require('metrics.tarantool.ssl').set_source(nil)
    end)
end

g.test_hotreload_preserves_event_loop_state = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        local function watcher_count()
            local count = 0
            for _, f in pairs(fiber.info()) do
                if f.name == 'metrics_ev_loop_watcher' then
                    count = count + 1
                end
            end
            return count
        end

        metrics.clear()
        metrics.cfg{include = {'event_loop'}}
        metrics.collect{invoke_callbacks = true}
        t.assert_equals(watcher_count(), 1)
        fiber.sleep(0.3)

        local before = utils.find_metric('tnt_ev_loop_samples_total',
            metrics.collect{invoke_callbacks = true})[1].value

        metrics = rawget(_G, 'package_reload')()

        metrics.cfg{include = 'none'}
        fiber.sleep(0.15)
        t.assert_equals(watcher_count(), 0)
        t.assert_equals(#metrics.collect{invoke_callbacks = true}, 0)

        metrics.cfg{include = {'event_loop'}}
        local after_reload = utils.find_metric('tnt_ev_loop_samples_total',
            metrics.collect{invoke_callbacks = true})[1].value
        t.assert_ge(after_reload, before)
        t.assert_equals(watcher_count(), 1)

        fiber.sleep(0.25)
        local later = utils.find_metric('tnt_ev_loop_samples_total',
            metrics.collect{invoke_callbacks = true})[1].value
        t.assert_gt(later, after_reload)
        t.assert_equals(watcher_count(), 1)

        metrics.cfg{include = 'none'}
        metrics.clear()
    end)
end
