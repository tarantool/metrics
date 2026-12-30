-- Linux is the only supported platform
if jit.os ~= 'Linux' then
    return { update = function() end }
end

local registry = require('metrics.api').registry
local stash = require('metrics.stash')
local utils = require('metrics.utils')
local psutils = require('metrics.psutils.psutils_linux')

local state = stash.get(stash.name.cpu_extended)
state.collectors = state.collectors or {}
state.threads = state.threads or {}
local collectors_list = state.collectors
local threads = state.threads

local instance_file = arg[0]

local function update_cpu_metrics()
    -- Detect a mid-flight disable: either this update was unregistered as
    -- a callback (the cfg group path), or the group was disabled through
    -- delete_collectors() while a manual callback wrapper was in flight,
    -- which clears the shared list. Both cases must not register gauges
    -- after the group has been disabled.
    local registered = registry.callbacks[update_cpu_metrics] ~= nil
    local had_collectors = next(collectors_list) ~= nil
    local cpu_number = psutils.get_cpu_count()
    local cpu_time = psutils.get_cpu_time()
    local cpu_busy_time = psutils.get_cpu_busy_time()
    local process_cpu_time = psutils.get_process_cpu_time()
    if registered and registry.callbacks[update_cpu_metrics] == nil then
        return
    end
    if had_collectors and next(collectors_list) == nil then
        return
    end

    collectors_list.cpu_number = utils.set_gauge('cpu_number',
        'The number of processors available to the instance',
        cpu_number, nil, nil, {default = true})

    collectors_list.cpu_time = utils.set_gauge('cpu_time',
        'Total CPU time on a host or in a container',
        cpu_time, nil, nil, {default = true})

    if cpu_busy_time == nil then
        if collectors_list.cpu_busy_time ~= nil then
            collectors_list.cpu_busy_time:remove({})
        end
    else
        collectors_list.cpu_busy_time = utils.set_gauge('cpu_busy_time',
            'Total CPU busy time on a host or in a container',
            cpu_busy_time, nil, nil, {default = true})
    end

    local new_threads = {}
    for _, thread_info in ipairs(process_cpu_time) do
        local labels = {
            thread_name = thread_info.comm,
            thread_pid = thread_info.pid,
            file_name = instance_file,
        }

        local utime_labels = table.copy(labels)
        utime_labels.kind = 'user'
        collectors_list.cpu_thread = utils.set_gauge('cpu_thread', 'Tarantool thread cpu time',
            thread_info.utime, utime_labels, nil, {default = true})

        local stime_labels = table.copy(labels)
        stime_labels.kind = 'system'
        collectors_list.cpu_thread = utils.set_gauge('cpu_thread', 'Tarantool thread cpu time',
            thread_info.stime, stime_labels, nil, {default = true})

        threads[thread_info.pid] = nil
        new_threads[thread_info.pid] = labels
    end

    -- The list may be cleared without the threads (a group disable calls
    -- delete_collectors() on the list only), so guard the cleanup: with an
    -- empty process list the cpu_thread gauge may not exist.
    if collectors_list.cpu_thread ~= nil then
        for _, thread_info in pairs(threads) do
            thread_info.kind = 'user'
            collectors_list.cpu_thread:remove(thread_info)

            thread_info.kind = 'system'
            collectors_list.cpu_thread:remove(thread_info)
        end
    end
    state.threads = new_threads
    threads = new_threads
end

local function clear_cpu_metrics()
    utils.delete_collectors(collectors_list)
    table.clear(state.threads)
end

return {
    update = update_cpu_metrics,
    list = collectors_list,
    clear = clear_cpu_metrics,
}
