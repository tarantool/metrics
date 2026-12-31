-- Linux is the only supported platform
if jit.os ~= 'Linux' then
    return { update = function() end }
end

local registry = require('metrics.api').registry
local stash = require('metrics.stash')
local utils = require('metrics.utils')
local psutils = require('metrics.psutils.psutils_linux')

local state = stash.get(stash.name.memory_limit)
state.collectors = state.collectors or {}
local collectors_list = state.collectors

local function update_memory_metrics()
    -- Detect a mid-flight disable: either this update was unregistered as
    -- a callback (the cfg group path), or the group was disabled through
    -- delete_collectors() while a manual callback wrapper was in flight,
    -- which clears the shared list. Both cases must not register the gauge
    -- after the group has been disabled.
    local registered = registry.callbacks[update_memory_metrics] ~= nil
    local had_collectors = next(collectors_list) ~= nil
    local memory_limit = psutils.get_memory_limit()
    if registered and registry.callbacks[update_memory_metrics] == nil then
        return
    end
    if had_collectors and next(collectors_list) == nil then
        return
    end
    if memory_limit == nil then
        if collectors_list.memory_limit ~= nil then
            collectors_list.memory_limit:remove({})
        end
        return
    end
    collectors_list.memory_limit = utils.set_gauge('memory_limit',
        'Memory limit from visible cgroups or host RAM size',
        memory_limit, nil, nil, {default = true})
end

local function clear_memory_metrics()
    utils.delete_collectors(collectors_list)
end

return {
    update = update_memory_metrics,
    list = collectors_list,
    clear = clear_memory_metrics,
}
