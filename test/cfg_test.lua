local t = require('luatest')
local group = t.group('cfg')

local utils = require('test.utils')

local function is_metrics_configured_with_box_cfg(srv)
    return srv:eval([[
        if type(box.cfg) ~= 'table' then
            return false
        end

        return box.cfg.metrics ~= nil
    ]])
end

group.before_all(utils.create_server)

group.after_all(utils.drop_server)

group.before_each(function(g)
    -- Reset to defaults.
    g.server:exec(function()
        require('metrics').cfg{
            include = 'all',
            exclude = {},
            labels = {},
            ev_loop_threshold = 200,
        }
        require('metrics').clear()
    end)
end)

group.before_test('test_default', function(g)
    -- Need clean unconfigured server.
    utils.drop_server(g)
    utils.create_server(g)
end)

group.test_default = function(g)
    t.skip_if(
        is_metrics_configured_with_box_cfg(g.server),
        "Tarantool configures built-in metrics with box.cfg on its own, " ..
        "can't test clean instance"
    )

    local cfg = g.server:eval([[
        local metrics = require('metrics')
        return metrics.cfg{}
    ]])

    t.assert_equals(cfg, {
        include = 'all',
        exclude = {},
        labels = {},
        ev_loop_threshold = 200,
    })

    local observations = g.server:eval([[
        local metrics = require('metrics')
        return metrics.collect{invoke_callbacks = true}
    ]])

    local expected_metrics = {
        'tnt_info_uptime', 'tnt_info_memory_lua',
        'tnt_net_sent_total', 'tnt_slab_arena_used',
    }

    for _, expected in ipairs(expected_metrics) do
        local obs = utils.find_metric(expected, observations)
        t.assert_not_equals(obs, nil, ("metric %q found"):format(expected))
    end
end

group.before_test('test_read_before_init', function(g)
    -- Need clean unconfigured server.
    utils.drop_server(g)
    utils.create_server(g)
end)

group.test_read_before_init = function(g)
    t.skip_if(
        is_metrics_configured_with_box_cfg(g.server),
        "Tarantool configures built-in metrics with box.cfg on its own, " ..
        "can't test clean instance"
    )

    t.assert_error_msg_contains(
        'Call metrics.cfg{} first',
        function()
            g.server:eval([[
                local metrics = require('metrics')
                return metrics.cfg.include
            ]])
        end)
end

group.test_table_value = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        metrics.cfg{
            include = {'info'}
        }
        t.assert_equals(metrics.cfg.include, {'info'})
    end)
end

group.test_change_value = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local cfg = metrics.cfg{
            include = {'info'},
        }
        t.assert_equals(cfg['include'], {'info'})
    end)
end

group.test_table_is_immutable = function(g)
    g.server:exec(function()
        local metrics = require('metrics')

        t.assert_error_msg_contains(
            'Use metrics.cfg{} instead',
            function()
                ---@diagnostic disable-next-line: inject-field
                metrics.cfg.include = {'info'}
            end
        )

        t.assert_error_msg_contains(
            'Use metrics.cfg{} instead',
            function()
                ---@diagnostic disable-next-line: inject-field
                metrics.cfg.newfield = 'newvalue'
            end
        )
    end)
end

local matrix = {
    -- {category: string, includes: string, excludes: string, linux_only: boolean}
    {'info', 'tnt_info_uptime', 'tnt_info_memory_lua'},
    {'cpu_extended', 'tnt_cpu_thread', 'tnt_info_memory_lua', true},
    {'network', 'tnt_net_sent_total', 'tnt_info_memory_lua'},
    {'operations', 'tnt_stats_op_total', 'tnt_info_memory_lua'},
    {'system', 'tnt_cfg_current_time', 'tnt_info_memory_lua'},
    -- TODO: add more caterories
}

for _, row in ipairs(matrix) do
    local m_category, m_include, m_exclude, m_linux_only = unpack(row)

    group[('test_include_%s'):format(m_category)] = function(g)
        g.server:exec(function(category, include, exclude, linux_only)
            t.skip_if(linux_only and jit.os ~= 'Linux', 'Linux is the only supported platform')
            local metrics = require('metrics')
            local utils = require('test.utils') -- luacheck: ignore 431

            metrics.cfg{
                include = {category},
            }

            local default_metrics = metrics.collect{invoke_callbacks = true}
            local included = utils.find_metric(include, default_metrics)
            t.assert_not_equals(included, nil)
            local excluded = utils.find_metric(exclude, default_metrics)
            t.assert_equals(excluded, nil)
        end, {m_category, m_include, m_exclude, m_linux_only})
    end
    group[('test_exclude_%s'):format(m_category)] = function(g)
        g.server:exec(function(category, include, exclude, linux_only)
            t.skip_if(linux_only and jit.os ~= 'Linux', 'Linux is the only supported platform')
            local metrics = require('metrics')
            local utils = require('test.utils') -- luacheck: ignore 431

            metrics.cfg{
                exclude = {category},
            }

            local default_metrics = metrics.collect{invoke_callbacks = true}
            local uptime = utils.find_metric(exclude, default_metrics)
            t.assert_not_equals(uptime, nil)
            local memlua = utils.find_metric(include, default_metrics)
            t.assert_equals(memlua, nil)
        end, {m_category, m_include, m_exclude, m_linux_only})
    end
end

group.test_call_without_args = function(g)
    g.server:exec(function()
        local metrics = require('metrics')

        metrics.cfg{include = {'info'}, ev_loop_threshold = 50}
        local cfg = metrics.cfg()
        t.assert_equals(cfg.include, {'info'})
        t.assert_equals(cfg.ev_loop_threshold, 50)
    end)
end

group.test_call_with_empty_table = function(g)
    g.server:exec(function()
        local metrics = require('metrics')

        local cfg = metrics.cfg{}
        t.assert_equals(cfg.include, 'all')
        t.assert_equals(cfg.ev_loop_threshold, 200)
    end)
end

group.test_ev_loop_threshold = function(g)
    g.server:exec(function()
        local metrics = require('metrics')

        t.assert_equals(metrics.cfg.ev_loop_threshold, 200)

        metrics.cfg{ev_loop_threshold = 0.5}
        t.assert_equals(metrics.cfg.ev_loop_threshold, 0.5)

        metrics.cfg{include = {'info'}}
        t.assert_equals(metrics.cfg.ev_loop_threshold, 0.5)

        t.assert_error_msg_contains(
            'ev_loop_threshold must be a positive number',
            function()
                metrics.cfg{ev_loop_threshold = -1}
            end)

        t.assert_error_msg_contains(
            'ev_loop_threshold must be a positive number',
            function()
                metrics.cfg{ev_loop_threshold = 0}
            end)

        t.assert_error_msg_contains(
            'ev_loop_threshold',
            function()
                ---@diagnostic disable-next-line: inject-field
                metrics.cfg{ev_loop_threshold = 'big'}
            end)
    end)
end

group.test_include_with_exclude = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{
            include = {'info', 'memory'},
            exclude = {'memory'},
        }

        local default_metrics = metrics.collect{invoke_callbacks = true}
        local uptime = utils.find_metric('tnt_info_uptime', default_metrics)
        t.assert_not_equals(uptime, nil)
        local memlua = utils.find_metric('tnt_info_memory_lua', default_metrics)
        t.assert_equals(memlua, nil)
    end)
end

group.test_custom_selectors = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        local crud = metrics.namespace('roles.crud-router')
        local queue = metrics.namespace('roles.queue')

        metrics.cfg{
            include = {'info', 'roles.crud-router'},
            exclude = {'roles.crud-router.errors'},
        }

        crud:gauge('crud_requests'):set(1)
        crud:gauge('errors'):set(1)
        queue:gauge('queue_requests'):set(1)

        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('tnt_info_uptime',
                                             observations), nil)
        t.assert_not_equals(utils.find_metric('crud_requests', observations),
                            nil)
        t.assert_equals(utils.find_metric('errors', observations), nil)
        t.assert_equals(utils.find_metric('queue_requests', observations), nil)
    end)
end

group.test_failover_without_source_filters_application_metrics = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        metrics.gauge('application_metric', nil,
                      {selector = 'application.metric'}):set(42)
        metrics.cfg{include = {'failover'}}
        t.assert_equals(metrics.collect{invoke_callbacks = true}, {})
        metrics.cfg{include = {'failover', 'application.metric'}}
        utils.assert_observations(metrics.collect{invoke_callbacks = true}, {
            {'application_metric', 42, {}},
        })
    end)
end

group.after_test('test_failover_individual_selector_enables_group', function(g)
    g.server:exec(function()
        require('metrics.tarantool.failover').set_source(nil)
    end)
end)

group.test_failover_individual_selector_enables_group = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local failover = require('metrics.tarantool.failover')
        local utils = require('test.utils') -- luacheck: ignore 431
        failover.set_source(function()
            return {
                active = true, uptime = 42,
                replicasets = {rs1 = {i1 = 'alive'}},
            }
        end)
        metrics.cfg{include = {'failover.coordinator_active'}}
        utils.assert_observations(metrics.collect{invoke_callbacks = true}, {
            {'tarantool_coordinator_active', 1, {}},
        })
        t.assert_equals(failover.list.coordinator_active.metainfo,
                        {selector = 'failover.coordinator_active'})
    end)
end

group.test_custom_selectors_reconfiguration = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        local crud = metrics.namespace('roles.crud-router')
        local queue = metrics.namespace('roles.queue')

        crud:gauge('crud_requests'):set(1)
        queue:gauge('queue_requests'):set(1)

        metrics.cfg{
            include = {'roles.crud-router'},
            exclude = {},
        }

        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('crud_requests', observations),
                            nil)
        t.assert_equals(utils.find_metric('queue_requests', observations), nil)

        metrics.cfg{
            include = {'roles.queue'},
            exclude = {},
        }

        observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('crud_requests', observations), nil)
        t.assert_not_equals(utils.find_metric('queue_requests', observations),
                            nil)
    end)
end

group.test_custom_selectors_exclude_all = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        local crud = metrics.namespace('roles.crud-router')

        metrics.cfg{
            include = {'roles.crud-router'},
            exclude = {'all'},
        }

        crud:gauge('crud_requests'):set(1)

        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('crud_requests', observations), nil)
    end)
end

group.test_custom_selectors_include_all_exclude_all = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431
        local crud = metrics.namespace('roles.crud-router')

        metrics.cfg{
            include = {'all'},
            exclude = {'all'},
        }

        crud:gauge('crud_requests'):set(1)

        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('tnt_info_uptime', observations), nil)
        t.assert_equals(utils.find_metric('crud_requests', observations), nil)
    end)
end

group.test_cfg_clean_user_metrics = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        local my_gauge = metrics.gauge('my_custom_metric',
                                       'My custom metric')
        my_gauge:set(42)

        metrics.cfg{
            include = {'info'},
            exclude = {},
        }

        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('my_custom_metric',
                                             observations), nil)
    end)
end

group.test_include_none = function(g)
    g.server:exec(function()
        local metrics = require('metrics')

        metrics.cfg{
            include = 'none',
            exclude = {'memory'},
        }

        local default_metrics = metrics.collect{invoke_callbacks = true}
        t.assert_equals(default_metrics, {})
    end)
end

group.test_labels = function(g)
    g.server:exec(function()
        local metrics = require('metrics')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.cfg{
            labels = {mylabel = 'myvalue'},
        }

        local default_metrics = metrics.collect{invoke_callbacks = true}
        local uptime = utils.find_obs('tnt_info_uptime', {mylabel = 'myvalue'}, default_metrics)
        t.assert_equals(uptime.label_pairs, {mylabel = 'myvalue'})

        metrics.cfg{
            labels = {},
        }

        default_metrics = metrics.collect{invoke_callbacks = true}
        uptime = utils.find_obs('tnt_info_uptime', {}, default_metrics)
        t.assert_equals(uptime.label_pairs, {})
    end)
end
