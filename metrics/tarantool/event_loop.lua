local utils = require('metrics.utils')
local metrics_api = require('metrics.api')
local Shared = require('metrics.collectors.shared')
local fiber = require('fiber')
local clock = require('clock')
local const = require('metrics.const')
local stash = require('metrics.stash')

local SAMPLE_INTERVAL = 0.1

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

local state = stash.get(stash.name.event_loop)

if state.stats == nil then
    state.stats = {
        samples = 0,
        slow_samples = 0,
        max_time = 0,
    }
end

if state.epoch == nil then
    state.epoch = 0
end

local collectors_list = state.collectors

if collectors_list == nil then
    collectors_list = {}
    state.collectors = collectors_list
end

local update_info_metrics

local function is_registered(collector)
    return collector.registry ~= nil and
           collector.registry:find(collector.kind, collector.name) == collector
end

local function aggregate_observation(collector, value)
    return {{
        metric_name = collector.name,
        label_pairs = collector:append_global_labels({}),
        value = value,
        timestamp = fiber.time64(),
    }}
end

local SamplesCounter = Shared:new_class('counter')

function SamplesCounter:collect()
    if not is_registered(self) then
        return {}
    end

    return aggregate_observation(self, state.stats.samples)
end

local SlowSamplesCounter = Shared:new_class('counter')

function SlowSamplesCounter:collect()
    if not is_registered(self) then
        return {}
    end

    return aggregate_observation(self, state.stats.slow_samples)
end

local PeakGauge = Shared:new_class('gauge', {'set', 'inc', 'dec'})

function PeakGauge:collect()
    if not is_registered(self) then
        return {}
    end

    local value = state.stats.max_time
    state.stats.max_time = 0

    return aggregate_observation(self, value)
end

local function find_or_create_aggregate(class, name, help)
    local registry = metrics_api.registry
    local existing = registry:find(class.kind, name)
    if existing ~= nil and getmetatable(existing) ~= class then
        registry:unregister(existing)
    end

    return registry:find_or_create(class, name, help, {default = true})
end

local function is_callback_active()
    local metainfo = metrics_api.registry.callbacks[update_info_metrics]

    return metainfo ~= nil and metrics_api.registry:is_enabled(metainfo)
end

local function threshold()
    local cfg = stash.get(stash.name.cfg)

    return cfg.ev_loop_threshold or const.EV_LOOP_THRESHOLD
end

local function update_stats(ev_once_time)
    local stats = state.stats

    stats.samples = stats.samples + 1

    if ev_once_time > threshold() then
        stats.slow_samples = stats.slow_samples + 1
    end

    if ev_once_time > stats.max_time then
        stats.max_time = ev_once_time
    end
end

local function watcher_fiber(epoch)
    local deadline = clock.monotonic() + SAMPLE_INTERVAL

    while state.epoch == epoch do
        local now = clock.monotonic()
        while now < deadline and state.epoch == epoch do
            fiber.sleep(deadline - now)
            now = clock.monotonic()
        end

        if state.epoch ~= epoch then
            return
        end

        update_stats(math.max(0, now - deadline) * 1000)

        deadline = now + SAMPLE_INTERVAL
    end
end

local function start_watcher()
    -- A non-daemon fiber blocks the exit of a script without box.cfg{},
    -- so the watcher is started only on a configured instance.
    if not utils.box_is_configured() then
        return
    end

    if state.watcher ~= nil and state.watcher:status() ~= 'dead' then
        return
    end

    local w = fiber.create(watcher_fiber, state.epoch)
    w:name('metrics_ev_loop_watcher')
    state.watcher = w
end

local function stop_watcher()
    state.epoch = state.epoch + 1
    state.stats.max_time = 0

    local w = state.watcher
    state.watcher = nil

    if w ~= nil then
        pcall(fiber.kill, w)
    end
end

update_info_metrics = function()
    if not is_callback_active() then
        return
    end

    local epoch = state.epoch

    start_watcher()

    local ev_once_time, ev_prolog, ev_epilog = evloop_time()

    if not is_callback_active() or state.epoch ~= epoch then
        return
    end

    collectors_list.ev_loop_time = utils.set_gauge('ev_loop_time', 'Event loop time (ms)',
        ev_once_time, nil, nil, {default = true})
    collectors_list.ev_prolog_time = utils.set_gauge('ev_loop_prolog_time', 'Event loop prolog time (ms)',
        ev_prolog, nil, nil, {default = true})
    collectors_list.ev_epilog_time = utils.set_gauge('ev_loop_epilog_time', 'Event loop epilog time (ms)',
        ev_epilog, nil, nil, {default = true})
    collectors_list.ev_loop_samples = find_or_create_aggregate(SamplesCounter,
        'tnt_ev_loop_samples_total',
        'Number of event loop watcher samples')
    collectors_list.ev_loop_slow_samples = find_or_create_aggregate(
        SlowSamplesCounter, 'tnt_ev_loop_slow_samples_total',
        'Number of watcher wakeups delayed above the threshold')
    collectors_list.ev_loop_time_max = find_or_create_aggregate(PeakGauge,
        'tnt_ev_loop_time_max',
        'Max watcher wakeup delay over the last collection interval (ms)')
end

return {
    update = update_info_metrics,
    stop = stop_watcher,
    list = collectors_list,
}
