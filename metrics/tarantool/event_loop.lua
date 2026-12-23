local utils = require('metrics.utils')
local fiber = require('fiber')
local clock = require('clock')
local const = require('metrics.const')
local stash = require('metrics.stash')

local SAMPLE_INTERVAL = 0.1

local collectors_list = {}

local ev_now_64 = function() return 1e3*fiber.time64() end

local function evloop_time()
	fiber.sleep(0) -- setups watcher to the start of next ev_run

	local e0, w0 = ev_now_64(), clock.time64()
	fiber.sleep(0) -- rotates single loop
	local e1, w1 = ev_now_64(), clock.time64()

	-- e0 <= w0 <= e1 <= w1 (if ntp is ok)
    local ev_loop_time, ev_prolog, ev_epilog
    if e1 <= w1 then
        -- lag from the start of the loop till current fiber (must be as little as possible)
        ev_prolog = w1-e1
    else
        ev_prolog = 0
    end
    if w0 <= e1 then
        -- the epilog of previous ev_once
        ev_epilog = e1-w0
    else
        ev_epilog = 0
    end

    if e0 < e1 then
        -- diff between 2 neighbour ev_once's
        ev_loop_time = e1-e0
    else
        ev_loop_time = 0
    end

	return tonumber(ev_loop_time/1e3)/1e3, tonumber(ev_prolog/1e3)/1e3, tonumber(ev_epilog/1e3)/1e3
end

local stats = {
    iterations = 0,
    slow_iterations = 0,
    max_time = 0,
}

local watcher = nil

local function threshold()
    local cfg = stash.get(stash.name.cfg)

    return cfg.ev_loop_threshold or const.EV_LOOP_THRESHOLD
end

local function update_stats(ev_once_time)
    stats.iterations = stats.iterations + 1

    if ev_once_time > threshold() then
        stats.slow_iterations = stats.slow_iterations + 1
    end

    if ev_once_time > stats.max_time then
        stats.max_time = ev_once_time
    end
end

local function watcher_fiber()
    while true do
        local ok, ev_once_time = pcall(evloop_time)
        if ok then
            update_stats(ev_once_time)
        end

        fiber.sleep(SAMPLE_INTERVAL)
    end
end

local function start_watcher()
    -- A non-daemon fiber blocks the exit of a script without box.cfg{},
    -- so the watcher is started only on a configured instance.
    if not utils.box_is_configured() then
        return
    end

    if watcher ~= nil and watcher:status() ~= 'dead' then
        return
    end

    local w = fiber.create(watcher_fiber)
    w:name('metrics_ev_loop_watcher')
    watcher = w
end

local function stop_watcher()
    local w = watcher
    watcher = nil

    if w ~= nil then
        pcall(fiber.kill, w)
    end
end

local function update_info_metrics()
    start_watcher()

    local ev_once_time, ev_prolog, ev_epilog = evloop_time()
    update_stats(ev_once_time)

    collectors_list.ev_loop_time = utils.set_gauge('ev_loop_time', 'Event loop time (ms)',
        ev_once_time, nil, nil, {default = true})
    collectors_list.ev_prolog_time = utils.set_gauge('ev_loop_prolog_time', 'Event loop prolog time (ms)',
        ev_prolog, nil, nil, {default = true})
    collectors_list.ev_epilog_time = utils.set_gauge('ev_loop_epilog_time', 'Event loop epilog time (ms)',
        ev_epilog, nil, nil, {default = true})
    collectors_list.ev_loop_iterations = utils.set_counter('ev_loop_iterations_total',
        'Number of measured event loop iterations', stats.iterations, nil, nil, {default = true})
    collectors_list.ev_loop_slow_iterations = utils.set_counter('ev_loop_slow_iterations_total',
        'Number of event loop iterations above the threshold', stats.slow_iterations, nil, nil,
        {default = true})
    collectors_list.ev_loop_time_max = utils.set_gauge('ev_loop_time_max',
        'Max event loop time over the last collection interval (ms)', stats.max_time, nil, nil,
        {default = true})

    stats.max_time = 0
end

return {
    update = update_info_metrics,
    stop = stop_watcher,
    list = collectors_list,
}
