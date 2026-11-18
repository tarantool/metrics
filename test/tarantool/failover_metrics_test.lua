#!/usr/bin/env tarantool

local t = require('luatest')
local fiber = require('fiber')
local metrics = require('metrics')
local failover = require('metrics.tarantool.failover')
local utils = require('test.utils')
local g = t.group('failover_metrics')

local function configure(include, exclude, labels)
    metrics.cfg{
        include = include or {'failover'},
        exclude = exclude or {},
        labels = labels or {alias = 'coordinator-uuid'},
    }
end

local function collect()
    return metrics.collect{invoke_callbacks = true}
end

local function snapshot()
    return {
        alias = 'coordinator-uuid',
        active = true,
        uptime = 42,
        replicasets = {rs1 = {instance1 = 'alive'}},
    }
end

local function reset()
    failover.set_source(nil)
    metrics.clear()
end

g.after_each(reset)

-- Collection without a source produces no failover observations.
g.test_no_source = function()
    configure()
    t.assert_equals(collect(), {})
    t.assert_equals(failover.list, {})
    configure({'failover.tnt_info_uptime'})
    t.assert_equals(collect(), {})
    t.assert_equals(failover.list, {})
end

-- Registering a source leaves collection disabled until the group is enabled.
g.test_registration_does_not_enable = function()
    configure('none')
    local calls = 0
    failover.set_source(function()
        calls = calls + 1
        return snapshot()
    end)
    t.assert_equals(collect(), {})
    t.assert_equals(calls, 0)
    t.assert_equals(failover.list, {})
    configure()
    t.assert_equals(#collect(), 3)
    t.assert_equals(calls, 1)
end

-- Each collection reads fresh state without yielding or changing the snapshot.
g.test_fresh_read_only_snapshot = function()
    local state = snapshot()
    local calls = 0
    failover.set_source(function()
        calls = calls + 1
        return state
    end)
    configure()
    local original = table.deepcopy(state)
    local csw = fiber.self():csw()
    local observations = collect()
    t.assert_equals(fiber.self():csw(), csw)
    t.assert_equals(state, original)
    utils.assert_observations(observations, {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
        {'tarantool_instance_status', 1, {
            alias = 'coordinator-uuid', replicaset = 'rs1',
            instance = 'instance1',
        }},
    })
    t.assert_equals(failover.list.coordinator_active.help,
                    'Whether the failover coordinator is active')
    state.active = false
    state.uptime = 43
    state.replicasets.rs1.instance1 = 'uncallable'
    observations = collect()
    t.assert_equals(calls, 2)
    t.assert_equals(utils.find_metric('tarantool_coordinator_active',
        observations)[1].value, 0)
    t.assert_equals(utils.find_metric('tarantool_instance_status',
        observations)[1].value, 0)
    t.assert_equals(utils.find_metric('tnt_info_uptime', observations)[1].value,
                    43)
    for name, collector in pairs(failover.list) do
        t.assert_equals(collector.kind, 'gauge')
        t.assert_equals(collector.metainfo, {selector = 'failover.' .. name})
    end
end

g.test_individual_selectors = function()
    failover.set_source(snapshot)
    configure({'failover.instance_status'})
    utils.assert_observations(collect(), {
        {'tarantool_instance_status', 1, {
            alias = 'coordinator-uuid', replicaset = 'rs1',
            instance = 'instance1',
        }},
    })
    configure({'failover.coordinator_active'})
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
    })
    configure({'failover.tnt_info_uptime'})
    utils.assert_observations(collect(), {
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
    })
end

g.test_individual_exclude = function()
    failover.set_source(snapshot)
    configure()
    t.assert_equals(#collect(), 3)
    configure({'failover'}, {'failover.instance_status'})
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
    })
    configure({'failover'}, {'failover.tnt_info_uptime'})
    local observations = collect()
    t.assert_equals(#observations, 2)
    t.assert_equals(utils.find_metric('tnt_info_uptime', observations), nil)
    configure()
    t.assert_equals(utils.find_metric('tnt_info_uptime', collect())[1].value,
                    42)
end

g.test_excluded_selectors_do_not_read_source = function()
    local calls = 0
    failover.set_source(function()
        calls = calls + 1
        error('snapshot failed')
    end)
    for _, name in ipairs({'coordinator_active', 'instance_status',
                           'tnt_info_uptime'}) do
        local selectors = {'failover.' .. name}
        configure(selectors, selectors)
        t.assert_equals(collect(), {})
    end
    t.assert_equals(calls, 0)
    configure({'failover.tnt_info_uptime'})
    t.assert_error_msg_contains('snapshot failed', collect)
    t.assert_equals(calls, 1)
end

-- CE's helper replaces box.cfg with a table, so database collectors mistake
-- the runner for a configured instance. Test 'all' in a fresh process instead.
g.test_individual_exclude_all = function()
    local popen = require('popen')
    local builtin = debug.getinfo(metrics.collect).source
        :match('^@builtin') ~= nil
    local script = string.format([[
        local t = require('luatest')
        -- Use the same metrics implementation as the parent test.
        local rock_utils = require('test.rock_utils')
        if %s then
            rock_utils.remove_override('metrics')
            rock_utils.assert_builtin('metrics')
        else
            rock_utils.assert_nonbuiltin('metrics')
        end
        local metrics = require('metrics')
        local utils = require('test.utils')
        t.assert_type(box.cfg, 'function')
        require('metrics.tarantool.failover').set_source(function()
            return {
                active = true, uptime = 42,
                replicasets = {rs1 = {instance1 = 'alive'}},
            }
        end)
        metrics.cfg{
            include = {'all'},
            exclude = {'failover.coordinator_active'},
        }
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('tarantool_coordinator_active',
            observations), nil)
        t.assert_equals(#utils.find_metric('tarantool_instance_status',
            observations), 1)
        t.assert_equals(utils.find_metric('tnt_info_uptime',
            observations)[1].value, 42)
        metrics.cfg{
            include = {'all'},
            exclude = {'failover.tnt_info_uptime'},
        }
        observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('tnt_info_uptime', observations), nil)
        t.assert_equals(#utils.find_metric('tarantool_coordinator_active',
            observations), 1)
        t.assert_equals(#utils.find_metric('tarantool_instance_status',
            observations), 1)
    ]], tostring(builtin))
    -- Capture child assertion failures and close the process even on a timeout.
    local env = os.environ() -- luacheck: ignore 143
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

g.test_group_exclude_overrides_individual_include = function()
    local calls = 0
    failover.set_source(function()
        calls = calls + 1
        return snapshot()
    end)
    configure({'failover.instance_status'})
    t.assert_equals(#collect(), 1)
    configure({'failover.instance_status'}, {'failover'})
    t.assert_equals(collect(), {})
    t.assert_equals(calls, 1)
    t.assert_equals(failover.list, {})
    configure({'failover.instance_status'}, {'all'})
    t.assert_equals(collect(), {})
    t.assert_equals(calls, 1)
end

g.test_group_exclude_overrides_uptime_include = function()
    failover.set_source(snapshot)
    configure({'failover.tnt_info_uptime'})
    t.assert_equals(#collect(), 1)
    configure({'failover.tnt_info_uptime'}, {'failover'})
    t.assert_equals(collect(), {})
    t.assert_equals(failover.list, {})
end

g.test_mixed_group_and_selectors = function()
    failover.set_source(snapshot)
    local custom = metrics.gauge('application_metric', nil,
                                 {selector = 'application.metric'})
    custom:set(1)
    configure({'failover', 'application.metric'})
    local observations = collect()
    t.assert_equals(#observations, 4)
    t.assert_equals(#utils.find_metric('tarantool_coordinator_active',
        observations), 1)
    t.assert_equals(#utils.find_metric('tarantool_instance_status',
        observations), 1)
    t.assert_equals(utils.find_metric('tnt_info_uptime', observations)[1].value,
                    42)
    t.assert_equals(#utils.find_metric('application_metric', observations), 1)
    configure({'failover.instance_status', 'application.metric'})
    observations = collect()
    t.assert_equals(#observations, 2)
    t.assert_equals(utils.find_metric('tarantool_coordinator_active',
        observations), nil)
    configure({'failover'})
    observations = collect()
    t.assert_equals(#observations, 3)
    t.assert_equals(utils.find_metric('application_metric', observations), nil)

    failover.set_source(nil)
    t.assert_equals(collect(), {})
end

-- Only alive instances report 1; other and missing statuses report 0.
g.test_statuses = function()
    failover.set_source(function()
        return {
            active = false,
            uptime = 42,
            replicasets = {rs1 = {
                alive = 'alive', dead = 'dead', unknown = 'unknown',
                uncallable = 'uncallable', missing = false,
            }},
        }
    end)
    configure()
    local observations = collect()
    t.assert_equals(#observations, 7)
    for _, observation in ipairs(utils.find_metric('tarantool_instance_status',
        observations)) do
        local name = observation.label_pairs.instance
        t.assert_equals(observation.value, name == 'alive' and 1 or 0)
    end
end

-- Global labels can change alias but cannot override local instance labels.
g.test_global_labels = function()
    failover.set_source(snapshot)
    configure(nil, nil, {
        alias = 'explicit-alias', custom = 'label',
        replicaset = 'wrong-rs', instance = 'wrong-instance',
    })
    local observations = collect()
    local labels = utils.find_metric('tarantool_instance_status',
        observations)[1].label_pairs
    t.assert_equals(labels, {
        alias = 'explicit-alias', custom = 'label',
        replicaset = 'rs1', instance = 'instance1',
    })
    t.assert_equals(utils.find_metric('tarantool_coordinator_active',
        observations)[1].label_pairs.alias, 'explicit-alias')
    metrics.set_global_labels{alias = 'changed'}
    observations = collect()
    t.assert_equals(#observations, 3)
    for _, observation in ipairs(observations) do
        t.assert_equals(observation.label_pairs.alias, 'changed')
    end
    metrics.set_global_labels{}
    observations = collect()
    t.assert_equals(utils.find_metric('tarantool_coordinator_active',
        observations)[1].label_pairs, {})
end

-- Stable membership, including false statuses, does not remove observations.
g.test_remove_only_obsolete_observations = function()
    local state = snapshot()
    state.replicasets.rs1.removed = 'alive'
    state.replicasets.removed_rs = {removed_instance = 'alive'}
    failover.set_source(function() return state end)
    configure()
    t.assert_equals(#collect(), 5)

    local collector = failover.list.instance_status
    local remove = collector.remove
    local removed = {}
    collector.remove = function(self, labels)
        table.insert(removed, labels)
        return remove(self, labels)
    end

    t.assert_equals(#collect(), 5)
    t.assert_equals(removed, {})

    state.replicasets.rs1.instance1 = false
    local observations = collect()
    t.assert_equals(#observations, 5)
    t.assert_equals(removed, {})
    t.assert_equals(utils.find_obs('tarantool_instance_status', {
        alias = 'coordinator-uuid', replicaset = 'rs1', instance = 'instance1',
    }, observations).value, 0)

    state.replicasets.rs1.removed = nil
    state.replicasets.removed_rs = nil
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
        {'tarantool_instance_status', 0, {
            alias = 'coordinator-uuid', replicaset = 'rs1',
            instance = 'instance1',
        }},
    })
    t.assert_items_equals(removed, {
        {replicaset = 'rs1', instance = 'removed'},
        {replicaset = 'removed_rs', instance = 'removed_instance'},
    })
end

-- Removed or moved instances and replicasets leave no stale observations.
g.test_removed_and_moved_instances = function()
    local state = snapshot()
    state.replicasets.rs1.removed = 'alive'
    state.replicasets.removed_rs = {removed_instance = 'alive'}
    failover.set_source(function() return state end)
    configure()
    t.assert_equals(#collect(), 5)
    state.replicasets = {rs2 = {instance1 = 'alive'}}
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
        {'tarantool_instance_status', 1, {
            alias = 'coordinator-uuid', replicaset = 'rs2',
            instance = 'instance1',
        }},
    })
    state.replicasets = {}
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 42, {alias = 'coordinator-uuid'}},
    })
end

g.test_empty_replicasets_initial = function()
    failover.set_source(function()
        return {active = true, uptime = 10, replicasets = {}}
    end)
    configure()
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 10, {alias = 'coordinator-uuid'}},
    })
    t.assert_equals(failover.list.instance_status, nil)
end

g.test_multiple_replicasets = function()
    failover.set_source(function()
        return {
            active = true, uptime = 100,
            replicasets = {
                rs_a = {inst_a1 = 'alive', inst_a2 = 'dead'},
                rs_b = {inst_b1 = 'alive'},
            },
        }
    end)
    configure()
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 1, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 100, {alias = 'coordinator-uuid'}},
        {'tarantool_instance_status', 1, {
            alias = 'coordinator-uuid', replicaset = 'rs_a', instance = 'inst_a1',
        }},
        {'tarantool_instance_status', 0, {
            alias = 'coordinator-uuid', replicaset = 'rs_a', instance = 'inst_a2',
        }},
        {'tarantool_instance_status', 1, {
            alias = 'coordinator-uuid', replicaset = 'rs_b', instance = 'inst_b1',
        }},
    })
end

-- Replacing or detaching the source immediately clears old observations.
g.test_replace_and_detach = function()
    failover.set_source(snapshot)
    configure()
    collect()
    failover.set_source(function()
        return {
            active = false, uptime = 1,
            replicasets = {rs2 = {other = false}},
        }
    end)
    t.assert_equals(metrics.collect(), {})
    utils.assert_observations(collect(), {
        {'tarantool_coordinator_active', 0, {alias = 'coordinator-uuid'}},
        {'tnt_info_uptime', 1, {alias = 'coordinator-uuid'}},
        {'tarantool_instance_status', 0, {
            alias = 'coordinator-uuid', replicaset = 'rs2', instance = 'other',
        }},
    })
    failover.set_source(nil)
    t.assert_equals(metrics.collect(), {})
    t.assert_equals(collect(), {})
    t.assert_equals(failover.list, {})
end

-- Disabling clears collectors; re-enabling reads the retained source afresh.
g.test_disable_and_reenable = function()
    local calls = 0
    local state = snapshot()
    failover.set_source(function()
        calls = calls + 1
        return state
    end)
    configure()
    collect()
    configure({'failover'}, {'failover'})
    t.assert_equals(collect(), {})
    t.assert_equals(calls, 1)
    t.assert_equals(failover.list, {})
    t.assert_equals(metrics.collectors(), {})
    t.assert_equals(metrics.registry.callbacks[failover.update], nil)
    state.replicasets = {new_rs = {new_instance = 'alive'}}
    state.uptime = 43
    configure()
    local observations = collect()
    t.assert_equals(calls, 2)
    t.assert_equals(#observations, 3)
    t.assert_equals(utils.find_metric('tnt_info_uptime', observations)[1].value,
                    43)
    t.assert_equals(utils.find_metric('tarantool_instance_status',
        observations)[1].label_pairs, {
            alias = 'coordinator-uuid', replicaset = 'new_rs',
            instance = 'new_instance',
        })
end

-- Source errors propagate even after an earlier successful collection.
g.test_source_error_propagates = function()
    local broken = false
    failover.set_source(function()
        if broken then
            error('snapshot failed')
        end
        return snapshot()
    end)
    configure()
    collect()
    broken = true
    t.assert_error_msg_contains('snapshot failed', collect)
end

-- Source registration rejects values other than a function or nil.
g.test_invalid_source = function()
    t.assert_error_msg_contains('function', failover.set_source, {})
end

-- Uptime belongs to failover even when info is explicitly excluded.
g.test_uptime_without_info = function()
    failover.set_source(snapshot)
    configure({'info', 'failover'}, {'info'})
    local observations = collect()
    t.assert_equals(#observations, 3)
    t.assert_equals(utils.find_metric('tnt_info_uptime', observations)[1].value,
                    42)
end
