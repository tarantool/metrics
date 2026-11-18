local checks = require('checks')
local utils = require('metrics.utils')
local registry = require('metrics.api').registry

local collectors_list = {}
local source
local instances = {}
local selectors = {
    {selector = 'failover.coordinator_active'},
    {selector = 'failover.instance_status'},
    {selector = 'failover.tnt_info_uptime'},
}

--- Internal integration interface. Register, replace, or detach the source.
-- The EE coordinator calls set_source(provider), or set_source(nil) to detach.
-- Registration does not enable collection. Replacing or detaching the source
-- immediately clears its observations. Disabling the group clears its callback
-- and collectors, but retains the source for re-enabling.
--
-- The provider returns current cached monitoring state, for example:
-- {
--     alias = 'coordinator-uuid',
--     active = true,
--     uptime = 42,
--     replicasets = {
--         ['rs-001'] = {
--             ['instance-001'] = 'alive',
--             ['instance-002'] = 'uncallable',
--             ['instance-003'] = false,
--         },
--     },
-- }
-- active is a boolean; uptime is the coordinator's uptime in seconds.
-- The standalone coordinator does not call box.cfg(), so the info collector
-- does not also produce tnt_info_uptime.
-- Each replicaset maps instance names to status strings,
-- or false for missing status. Omit instances that are no longer monitored,
-- but include every monitored instance, even those ineligible to become master.
-- The optional alias is identity metadata: this collector ignores it. The
-- integration sets the default alias through global labels and merges user
-- labels over it.
--
-- The provider must not yield, access the network, run expensive checks, or
-- change failover state. Collection does not mutate the returned snapshot.
-- Provider errors propagate to the caller.
---@param snapshot_source function? Non-yielding, read-only snapshot provider.
local function set_source(snapshot_source)
    checks('?function')
    utils.delete_collectors(collectors_list)
    instances = {}
    source = snapshot_source
end

local function has_selected_metrics()
    for _, metainfo in ipairs(selectors) do
        if registry:is_enabled(metainfo) then
            return true
        end
    end
    return false
end

local function update()
    if source == nil or not has_selected_metrics() then
        return
    end

    local snapshot = source()

    if collectors_list.instance_status ~= nil then
        for _, labels in ipairs(instances) do
            local members = snapshot.replicasets[labels.replicaset]
            if members == nil or members[labels.instance] == nil then
                collectors_list.instance_status:remove(labels)
            end
        end
    end
    instances = {}

    collectors_list.coordinator_active = utils.set_gauge('coordinator_active',
        'Whether the failover coordinator is active', snapshot.active and 1 or 0,
        nil, 'tarantool_', {selector = 'failover.coordinator_active'})

    collectors_list.tnt_info_uptime = utils.set_gauge('info_uptime',
        'Tarantool uptime', snapshot.uptime, nil, nil,
        {selector = 'failover.tnt_info_uptime'})

    for replicaset, members in pairs(snapshot.replicasets) do
        for instance, status in pairs(members) do
            local labels = {replicaset = replicaset, instance = instance}
            collectors_list.instance_status = utils.set_gauge('instance_status',
                'Whether the monitored instance is alive',
                status == 'alive' and 1 or 0, labels, 'tarantool_',
                {selector = 'failover.instance_status'})
            table.insert(instances, labels)
        end
    end
end

return {
    set_source = set_source,
    update = update,
    list = collectors_list,
}
