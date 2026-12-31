#!/usr/bin/env tarantool

local t = require('luatest')
local g = t.group('psutils_linux')
local utils = require('test.utils')

g.before_all(function(cg)
    t.skip_if(jit.os ~= 'Linux', 'Linux is the only supported platform')
    utils.create_server(cg)

    cg.server:exec(function()
        local fio = require('fio')
        local fio_impl = table.deepcopy(fio)

        local psutils_mock = require('test.psutils_linux_test_payload')

        fio.open = function(path, mode)
            local mock_path = psutils_mock.files[path]
            if mock_path == nil then
                return nil, string.format('No such file or directory: %s', tostring(path))
            end
            return fio_impl.open(mock_path, mode)
        end
        fio.listdir = function(_)
            return fio_impl.listdir(psutils_mock.task_dir_path)
        end
    end)
end)

g.after_all(utils.drop_server)

g.test_get_cpu_time = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local expected = 138758
        t.assert_equals(psutils_linux.get_cpu_time(), expected)
    end)
end

g.test_get_process_cpu_time = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local expected = {
            {pid = 1, comm = 'tarantool', utime = 468, stime = 171, vsize = 867078144, rss = 12731},
            {pid = 12, comm = 'coio', utime = 0, stime = 0, vsize = 867078144, rss = 12805},
            {pid = 13, comm = 'iproto', utime = 118, stime = 534, vsize = 867078144, rss = 12844},
            {pid = 14, comm = 'wal', utime = 0, stime = 0, vsize = 867078144, rss = 12915},
        }
        t.assert_items_equals(psutils_linux.get_process_cpu_time(), expected)
    end)
end

g.test_get_cpu_count = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        t.assert_gt(psutils_linux.get_cpu_count(), 0)
    end)
end

g.test_get_process_stats = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local expected = {pid = 280908, comm = 'tarantool', utime = 222, stime = 111, vsize = 8679424, rss = 448,}
        t.assert_items_equals(psutils_linux.get_process_stats(), expected)
    end)
end

local function check_scenario(cg, opts)
    cg.server:exec(function(params)
        local psutils_mock = require('test.psutils_linux_test_payload')
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local ffi = require('ffi')

        local original_files = psutils_mock.files
        local scenario_files = {}
        if params.with_process_files then
            for path, file in pairs(psutils_mock.process_files) do
                scenario_files[path] = file
            end
        end
        for path, fixture in pairs(params.files or {}) do
            local file = psutils_mock[fixture]
            t.assert_not_equals(file, nil,
                ('unknown fixture %q for %s'):format(tostring(fixture), path))
            scenario_files[path] = file
        end
        psutils_mock.files = scenario_files

        local ok, err = pcall(function()
            if params.method ~= nil then
                local expected = params.expected
                if params.expected_seconds ~= nil then
                    expected = params.expected_seconds * tonumber(ffi.C.sysconf(2))
                end
                if params.expected_cap_by_host_cpus then
                    local host_cpus = ffi.C.get_nprocs_conf()
                    if expected > host_cpus then
                        expected = host_cpus
                    end
                end
                t.assert_equals(psutils_linux[params.method](psutils_linux), expected)
                return
            end

            local metrics = require('metrics')
            local utils = require('test.utils') -- luacheck: ignore 431
            local ticks = tonumber(ffi.C.sysconf(2))

            metrics.cfg{include = params.include, exclude = {}}
            local observations = metrics.collect{invoke_callbacks = true}

            for _, spec in ipairs(params.expected) do
                local expected_value = spec.value
                if spec.value_seconds ~= nil then
                    expected_value = spec.value_seconds * ticks
                end

                local obs = utils.find_metric(spec.name, observations)
                t.assert_not_equals(obs, nil,
                    ('metric %q collected'):format(spec.name))
                t.assert_equals(#obs, 1,
                    ('metric %q has one observation'):format(spec.name))
                t.assert_equals(obs[1].value, expected_value)
                t.assert_equals(obs[1].label_pairs, {})

                local collector = nil
                for _, c in pairs(metrics.collectors()) do
                    if c.name == spec.name then
                        collector = c
                        break
                    end
                end
                t.assert_not_equals(collector, nil,
                    ('collector %q registered'):format(spec.name))
                t.assert_equals(collector.help, spec.help)
                t.assert_equals(collector.metainfo.default, true)
            end

            metrics.cfg{include = params.include, exclude = params.include}
            observations = metrics.collect{invoke_callbacks = true}
            for _, spec in ipairs(params.expected) do
                t.assert_equals(utils.find_metric(spec.name, observations), nil,
                    ('metric %q absent after exclude'):format(spec.name))
            end

            metrics.cfg{include = params.include, exclude = {}}
            observations = metrics.collect{invoke_callbacks = true}
            for _, spec in ipairs(params.expected) do
                t.assert_not_equals(utils.find_metric(spec.name, observations), nil,
                    ('metric %q collected before clear'):format(spec.name))
            end

            metrics.clear()
            observations = metrics.collect{invoke_callbacks = true}
            for _, spec in ipairs(params.expected) do
                t.assert_equals(utils.find_metric(spec.name, observations), nil,
                    ('metric %q absent after clear'):format(spec.name))
            end
        end)

        psutils_mock.files = original_files
        if params.method == nil then
            require('metrics').clear()
        end
        if not ok then
            error(err)
        end
    end, {opts})
end

g.test_get_cpu_count_affinity = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/status'] = 'proc_self_status',
        },
        expected = 8,
    })
end

g.test_get_cpu_count_affinity_beyond_buffer = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/status'] = 'proc_self_status_long_groups',
        },
        expected = 5,
    })
end

g.test_get_cpu_count_v2 = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/proc/self/status'] = 'proc_self_status',
            ['/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max',
            ['/sys/fs/cgroup/test.slice/cpu.max'] = 'cgroup_cpu_max_limited',
        },
        expected = 2,
    })
end

g.test_get_cpu_count_v2_cpuset = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
        },
        expected = 5,
    })
end

g.test_get_cpu_count_v1 = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1_cpu',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_quota_us'] =
                'cgroup_v1_cpu_quota',
            ['/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_period_us'] =
                'cgroup_v1_cpu_period',
            ['/sys/fs/cgroup/cpuset/docker/abc/cpuset.effective_cpus'] =
                'cgroup_cpuset_effective_limited',
        },
        expected = 1.5,
    })
end

g.test_get_cpu_count_v1_cpuset_binding = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1_cpu',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_quota_us'] =
                'cgroup_v1_cpu_quota',
            ['/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_period_us'] =
                'cgroup_v1_cpu_period',
            ['/sys/fs/cgroup/cpuset/docker/abc/cpuset.effective_cpus'] =
                'cgroup_cpuset_effective_1cpu',
        },
        expected = 1,
    })
end

g.test_get_cpu_count_quota_capped_by_host = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max_huge',
        },
        expected = 10000,
        expected_cap_by_host_cpus = true,
    })
end

g.test_get_cpu_count_v2_child_quota = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max_1_5cpus',
            ['/sys/fs/cgroup/test.slice/cpu.max'] = 'cgroup_cpu_max_limited',
        },
        expected = 1.5,
    })
end

g.test_get_cpu_count_v2_parent_quota = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max_3cpus',
            ['/sys/fs/cgroup/test.slice/cpu.max'] = 'cgroup_cpu_max_limited',
        },
        expected = 2,
    })
end

g.test_get_cpu_count_combined_affinity = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/proc/self/status'] = 'proc_self_status_2cpus',
            ['/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max_3cpus',
        },
        expected = 2,
    })
end

g.test_get_cpu_count_combined_cpuset = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/proc/self/status'] = 'proc_self_status',
            ['/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.max'] = 'cgroup_cpu_max_6cpus',
        },
        expected = 5,
    })
end

g.test_get_cpu_busy_time_host = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        with_process_files = true,
        expected = 12197,
    })
end

g.test_get_cpu_busy_time_v2_read_error = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        with_process_files = true,
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
        },
        expected = nil,
    })
end

g.test_get_cpu_busy_time_v1_read_error = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        with_process_files = true,
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1_cpu',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
        },
        expected = nil,
    })
end

g.test_get_cpu_busy_time_v2 = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.stat'] = 'cgroup_v2_cpu_stat',
        },
        expected_seconds = 0.25,
    })
end

g.test_get_cpu_busy_time_v1 = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1_cpu',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpuacct.usage'] =
                'cgroup_v1_cpuacct_usage',
        },
        expected_seconds = 0.25,
    })
end

g.test_get_cpu_busy_time_v2_mount_root = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_mount_root',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2_mount_root',
            ['/sys/fs/cgroup/app/cpu.stat'] = 'cgroup_v2_cpu_stat',
        },
        expected_seconds = 0.25,
    })
end

g.test_get_cpu_busy_time_v2_hybrid = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_busy_time',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_hybrid',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2_hybrid',
            ['/sys/fs/cgroup/unified/test.slice/app.scope/cpu.stat'] =
                'cgroup_v2_cpu_stat',
        },
        expected_seconds = 0.25,
    })
end

g.test_get_cpu_count_v2_mount_root = function(cg)
    check_scenario(cg, {
        method = 'get_cpu_count',
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_mount_root',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2_mount_root',
            ['/sys/fs/cgroup/app/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
            ['/sys/fs/cgroup/app/cpu.max'] = 'cgroup_cpu_max_3cpus',
        },
        expected = 3,
    })
end

g.test_get_memory_cgroup_max = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max',
        },
        expected = 16036452 * 1024,
    })
end

g.test_get_memory_cgroup_max_limited = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max_limited',
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_invalid = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max_invalid',
        },
        expected = 16036452 * 1024,
    })
end

g.test_get_memory_cgroup_capped_by_host = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max_large',
        },
        expected = 16036452 * 1024,
    })
end

g.test_get_memory_cgroup_v2_nested = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/memory.max'] = 'cgroup_memory_max_4gb',
            ['/sys/fs/cgroup/test.slice/memory.max'] = 'cgroup_memory_max_limited',
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_v2_nested_child_wins = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/test.slice/app.scope/memory.max'] = 'cgroup_memory_max_limited',
            ['/sys/fs/cgroup/test.slice/memory.max'] = 'cgroup_memory_max_4gb',
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_v1 = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_limited',
            ['/sys/fs/cgroup/memory/docker/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_unlimited',
            ['/sys/fs/cgroup/memory/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_unlimited',
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_v1_hierarchical = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_unlimited',
            ['/sys/fs/cgroup/memory/docker/abc/memory.stat'] =
                'cgroup_v1_memory_stat_hierarchical',
        },
        expected = 1073741824,
    })
end

g.test_get_memory_cgroup_v1_limit_below_host_hierarchical = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_4gb',
            ['/sys/fs/cgroup/memory/docker/abc/memory.stat'] =
                'cgroup_v1_memory_stat_hierarchical',
        },
        expected = 1073741824,
    })
end

g.test_get_memory_cgroup_v1_limit_above_host_hierarchical = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_large',
            ['/sys/fs/cgroup/memory/docker/abc/memory.stat'] =
                'cgroup_v1_memory_stat_hierarchical',
        },
        expected = 1073741824,
    })
end

g.test_get_memory_cgroup_v1_unlimited = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo_no_total',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1',
            ['/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_unlimited',
        },
        expected = nil,
    })
end

g.test_get_memory_meminfo_no_total = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo_no_total',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max',
        },
        expected = nil,
    })
end

g.test_get_memory_cgroup_v2_mount_root = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_mount_root',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2_mount_root',
            ['/sys/fs/cgroup/app/memory.max'] = 'cgroup_memory_max_4gb',
        },
        expected = 4294967296,
    })
end

g.test_get_memory_cgroup_v2_hybrid = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_hybrid',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2_hybrid',
            ['/sys/fs/cgroup/unified/test.slice/app.scope/memory.max'] =
                'cgroup_memory_max_4gb',
        },
        expected = 4294967296,
    })
end

g.test_get_memory_cgroup_v1_mount_root = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v1_mount_root',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v1_mount_root',
            ['/sys/fs/cgroup/memory/app/memory.limit_in_bytes'] =
                'cgroup_v1_limit_bytes_limited',
        },
        expected = 2147483648,
    })
end

g.test_get_memory_meminfo_no_total_cgroup_limited = function(cg)
    check_scenario(cg, {
        method = 'get_memory_limit',
        files = {
            ['/proc/meminfo'] = 'proc_meminfo_no_total',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max_limited',
        },
        expected = 2147483648,
    })
end

g.test_memory_limit_metric = function(cg)
    check_scenario(cg, {
        include = {'memory_limit'},
        files = {
            ['/proc/meminfo'] = 'proc_meminfo',
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/sys/fs/cgroup/memory.max'] = 'cgroup_memory_max_limited',
        },
        expected = {
            {
                name = 'tnt_memory_limit',
                value = 2147483648,
                help = 'Memory limit from visible cgroups or host RAM size',
            },
        },
    })
end

g.test_memory_limit_metric_unknown = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local psutils_mock = require('test.psutils_linux_test_payload')
        local utils = require('test.utils') -- luacheck: ignore 431

        local original_files = psutils_mock.files
        local unknown_files = {
            ['/proc/meminfo'] = psutils_mock.proc_meminfo_no_total,
            ['/proc/self/cgroup'] = psutils_mock.proc_self_cgroup_v2,
            ['/proc/self/mountinfo'] = psutils_mock.proc_self_mountinfo_v2,
            ['/sys/fs/cgroup/memory.max'] = psutils_mock.cgroup_memory_max,
        }
        local known_files = {
            ['/proc/meminfo'] = psutils_mock.proc_meminfo,
            ['/proc/self/cgroup'] = psutils_mock.proc_self_cgroup_v2,
            ['/proc/self/mountinfo'] = psutils_mock.proc_self_mountinfo_v2,
            ['/sys/fs/cgroup/memory.max'] = psutils_mock.cgroup_memory_max_limited,
        }

        local ok, err = pcall(function()
            metrics.cfg{include = {'memory_limit'}, exclude = {}}

            psutils_mock.files = unknown_files
            local observations = metrics.collect{invoke_callbacks = true}
            t.assert_equals(utils.find_metric('tnt_memory_limit', observations), nil,
                'unknown memory limit is not exported')

            psutils_mock.files = known_files
            observations = metrics.collect{invoke_callbacks = true}
            local obs = utils.find_metric('tnt_memory_limit', observations)
            t.assert_not_equals(obs, nil, 'known memory limit is exported')
            t.assert_equals(#obs, 1)
            t.assert_equals(obs[1].value, 2147483648)

            psutils_mock.files = unknown_files
            observations = metrics.collect{invoke_callbacks = true}
            t.assert_equals(utils.find_metric('tnt_memory_limit', observations), nil,
                'memory limit observation is removed when limit becomes unknown')
        end)

        psutils_mock.files = original_files
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_memory_limit_inflight_disable = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local psutils_linux = require('metrics.psutils.psutils_linux')

        metrics.clear()
        metrics.cfg{include = {'memory_limit'}, exclude = {}}

        local original_get = psutils_linux.get_memory_limit
        local in_get = fiber.channel(1)
        local release = fiber.channel(1)
        local done = fiber.channel(1)

        local ok, err = pcall(function()
            psutils_linux.get_memory_limit = function()
                in_get:put(true)
                release:get()
                return 1024
            end

            fiber.new(function()
                metrics.collect{invoke_callbacks = true}
                done:put(true)
            end)

            t.assert_equals(in_get:get(), true)
            metrics.cfg{include = 'none'}
            release:put(true)
            t.assert_equals(done:get(), true)

            t.assert_equals(metrics.collect(), {})
            for _, collector in pairs(metrics.collectors()) do
                t.assert_not_equals(collector.name, 'tnt_memory_limit')
            end
        end)

        psutils_linux.get_memory_limit = original_get
        metrics.cfg{include = {'memory_limit'}, exclude = {}}
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_memory_limit_inflight_disable_manual_callback = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.clear()
        -- A manual callback wrapper is not the registered group callback,
        -- so the mid-flight disable must be detected through the cleared
        -- collectors list.
        metrics.cfg{include = 'all', exclude = {'memory_limit'}}
        local memory = require('metrics.psutils.memory')
        local wrapper = function()
            memory.update()
        end
        metrics.register_callback(wrapper)
        local original_get = psutils_linux.get_memory_limit
        -- The default mock files have no /proc/meminfo, so the limit is
        -- unknown and no gauge is registered; stub it for the setup phase.
        psutils_linux.get_memory_limit = function()
            return 1024
        end
        local in_get = fiber.channel(1)
        local release = fiber.channel(1)
        local done = fiber.channel(1)

        local ok, err = pcall(function()
            local observations = metrics.collect{invoke_callbacks = true}
            t.assert_not_equals(utils.find_metric('tnt_memory_limit', observations), nil)

            psutils_linux.get_memory_limit = function()
                in_get:put(true)
                release:get()
                return 1024
            end

            fiber.new(function()
                metrics.collect{invoke_callbacks = true}
                done:put(true)
            end)

            t.assert_equals(in_get:get(), true)
            metrics.cfg{include = 'none'}
            release:put(true)
            t.assert_equals(done:get(), true)

            t.assert_equals(metrics.collect(), {})
            for _, collector in pairs(metrics.collectors()) do
                t.assert_not_equals(collector.name, 'tnt_memory_limit')
            end
        end)

        psutils_linux.get_memory_limit = original_get
        metrics.unregister_callback(wrapper)
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_cpu_metrics_inflight_disable = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.clear()
        metrics.cfg{include = {'cpu_extended'}, exclude = {}}
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('tnt_cpu_number', observations), nil)

        local original_get = psutils_linux.get_cpu_count
        local in_get = fiber.channel(1)
        local release = fiber.channel(1)
        local done = fiber.channel(1)

        local ok, err = pcall(function()
            psutils_linux.get_cpu_count = function()
                in_get:put(true)
                release:get()
                return 1
            end

            fiber.new(function()
                metrics.collect{invoke_callbacks = true}
                done:put(true)
            end)

            t.assert_equals(in_get:get(), true)
            metrics.cfg{include = 'none'}
            release:put(true)
            t.assert_equals(done:get(), true)

            t.assert_equals(metrics.collect(), {})
            for _, collector in pairs(metrics.collectors()) do
                t.assert_not_equals(collector.name, 'tnt_cpu_number')
                t.assert_not_equals(collector.name, 'tnt_cpu_time')
                t.assert_not_equals(collector.name, 'tnt_cpu_busy_time')
                t.assert_not_equals(collector.name, 'tnt_cpu_thread')
            end
        end)

        psutils_linux.get_cpu_count = original_get
        metrics.cfg{include = {'cpu_extended'}, exclude = {}}
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_cpu_metrics_inflight_disable_manual_callback = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local metrics = require('metrics')
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local utils = require('test.utils') -- luacheck: ignore 431

        metrics.clear()
        -- A manual callback wrapper is not the registered group callback,
        -- so the mid-flight disable must be detected through the cleared
        -- collectors list.
        metrics.cfg{include = 'all', exclude = {'cpu_extended'}}
        local cpu = require('metrics.psutils.cpu')
        local wrapper = function()
            cpu.update()
        end
        metrics.register_callback(wrapper)
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('tnt_cpu_number', observations), nil)

        local original_get = psutils_linux.get_cpu_count
        local in_get = fiber.channel(1)
        local release = fiber.channel(1)
        local done = fiber.channel(1)

        local ok, err = pcall(function()
            psutils_linux.get_cpu_count = function()
                in_get:put(true)
                release:get()
                return 1
            end

            fiber.new(function()
                metrics.collect{invoke_callbacks = true}
                done:put(true)
            end)

            t.assert_equals(in_get:get(), true)
            metrics.cfg{include = 'none'}
            release:put(true)
            t.assert_equals(done:get(), true)

            t.assert_equals(metrics.collect(), {})
            for _, collector in pairs(metrics.collectors()) do
                t.assert_not_equals(collector.name, 'tnt_cpu_number')
                t.assert_not_equals(collector.name, 'tnt_cpu_time')
                t.assert_not_equals(collector.name, 'tnt_cpu_busy_time')
                t.assert_not_equals(collector.name, 'tnt_cpu_thread')
            end
        end)

        psutils_linux.get_cpu_count = original_get
        metrics.unregister_callback(wrapper)
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_cpu_thread_cleanup_after_clear = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local stash = require('metrics.stash')
        local utils = require('test.utils') -- luacheck: ignore 431
        local state = stash.get(stash.name.cpu_extended)

        metrics.clear()
        metrics.cfg{include = {'cpu_extended'}, exclude = {}}
        local observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('tnt_cpu_thread', observations), nil)
        t.assert_not_equals(next(state.threads), nil)

        require('metrics.psutils.cpu').clear()
        t.assert_equals(next(state.threads), nil,
            'clear() resets the thread list')

        -- A group disable clears the collectors list but not the threads;
        -- an update seeing no threads must not fail on the missing gauge.
        metrics.cfg{include = {'cpu_extended'}, exclude = {}}
        observations = metrics.collect{invoke_callbacks = true}
        t.assert_not_equals(utils.find_metric('tnt_cpu_thread', observations), nil)
        metrics.cfg{include = 'none'}

        local original_get = psutils_linux.get_process_cpu_time
        psutils_linux.get_process_cpu_time = function()
            return {}
        end
        metrics.cfg{include = {'cpu_extended'}, exclude = {}}
        observations = metrics.collect{invoke_callbacks = true}
        t.assert_equals(utils.find_metric('tnt_cpu_thread', observations), nil)
        t.assert_equals(next(state.threads), nil,
            'stale threads are dropped')
        psutils_linux.get_process_cpu_time = original_get

        metrics.clear()
    end)
end

g.test_cpu_busy_time_metric_read_error = function(cg)
    cg.server:exec(function()
        local metrics = require('metrics')
        local psutils_mock = require('test.psutils_linux_test_payload')
        local utils = require('test.utils') -- luacheck: ignore 431

        local original_files = psutils_mock.files
        local function make_files(with_cpu_stat)
            local files = table.copy(psutils_mock.process_files)
            files['/proc/self/cgroup'] = psutils_mock.proc_self_cgroup_v2_nested
            files['/proc/self/mountinfo'] = psutils_mock.proc_self_mountinfo_v2
            if with_cpu_stat then
                files['/sys/fs/cgroup/test.slice/app.scope/cpu.stat'] =
                    psutils_mock.cgroup_v2_cpu_stat
            end
            return files
        end

        local ok, err = pcall(function()
            metrics.cfg{include = {'cpu_extended'}, exclude = {}}

            psutils_mock.files = make_files(true)
            local observations = metrics.collect{invoke_callbacks = true}
            local obs = utils.find_metric('tnt_cpu_busy_time', observations)
            t.assert_not_equals(obs, nil)
            t.assert_equals(#obs, 1)
            t.assert_equals(obs[1].value, 25)

            psutils_mock.files = make_files(false)
            observations = metrics.collect{invoke_callbacks = true}
            t.assert_equals(utils.find_metric('tnt_cpu_busy_time', observations), nil)

            psutils_mock.files = make_files(true)
            observations = metrics.collect{invoke_callbacks = true}
            obs = utils.find_metric('tnt_cpu_busy_time', observations)
            t.assert_not_equals(obs, nil)
            t.assert_equals(obs[1].value, 25)
        end)

        psutils_mock.files = original_files
        metrics.clear()
        if not ok then
            error(err)
        end
    end)
end

g.test_cpu_metrics = function(cg)
    check_scenario(cg, {
        include = {'cpu_extended'},
        with_process_files = true,
        files = {
            ['/proc/self/cgroup'] = 'proc_self_cgroup_v2_nested',
            ['/proc/self/mountinfo'] = 'proc_self_mountinfo_v2',
            ['/proc/self/status'] = 'proc_self_status',
            ['/sys/fs/cgroup/test.slice/app.scope/cpu.stat'] = 'cgroup_v2_cpu_stat',
            ['/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective'] =
                'cgroup_cpuset_effective_limited',
            ['/sys/fs/cgroup/test.slice/cpu.max'] = 'cgroup_cpu_max_limited',
        },
        expected = {
            {
                name = 'tnt_cpu_number',
                value = 2,
                help = 'The number of processors available to the instance',
            },
            {
                name = 'tnt_cpu_time',
                value = 138758,
                help = 'Total CPU time on a host or in a container',
            },
            {
                name = 'tnt_cpu_busy_time',
                value_seconds = 0.25,
                help = 'Total CPU busy time on a host or in a container',
            },
        },
    })
end
