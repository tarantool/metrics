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
        local expected = 12184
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

g.test_get_page_size = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        t.assert_gt(psutils_linux.get_page_size(), 0)
    end)
end

g.test_get_process_stats = function(cg)
    cg.server:exec(function()
        local psutils_linux = require('metrics.psutils.psutils_linux')
        local expected = {pid = 280908, comm = 'tarantool', utime = 222, stime = 111, vsize = 8679424, rss = 448,}
        t.assert_items_equals(psutils_linux.get_process_stats(), expected)
    end)
end

local function check_cpu_metric(cg, opts)
    cg.server:exec(function(params)
        local psutils_mock = require('test.psutils_linux_test_payload')
        local psutils_linux = require('metrics.psutils.psutils_linux')

        local originals = {}
        local function set_file(path, fixture)
            if fixture == nil then
                return
            end
            if originals[path] == nil then
                originals[path] = {value = psutils_mock.files[path]}
            end
            psutils_mock.files[path] = psutils_mock[fixture]
        end

        set_file('/proc/self/cgroup', params.cgroup_path_file)
        set_file('/proc/self/status', params.status_file)
        for _, entry in ipairs(params.extra_files or {}) do
            set_file(entry[1], entry[2])
        end

        local ok, err = pcall(function()
            t.assert_equals(psutils_linux[params.method](psutils_linux), params.expected)
        end)

        for path, original in pairs(originals) do
            psutils_mock.files[path] = original.value
        end
        if not ok then
            error(err)
        end
    end, {opts})
end

g.test_get_cpu_count_affinity = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_count',
        status_file = 'proc_self_status',
        expected = 8,
    })
end

g.test_get_cpu_count_v2 = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_count',
        cgroup_path_file = 'proc_self_cgroup_v2_nested',
        status_file = 'proc_self_status',
        extra_files = {
            {'/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective',
                'cgroup_cpuset_effective_limited'},
            {'/sys/fs/cgroup/test.slice/app.scope/cpu.max', 'cgroup_cpu_max'},
            {'/sys/fs/cgroup/test.slice/cpu.max', 'cgroup_cpu_max_limited'},
        },
        expected = 2,
    })
end

g.test_get_cpu_count_v2_cpuset = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_count',
        cgroup_path_file = 'proc_self_cgroup_v2_nested',
        extra_files = {
            {'/sys/fs/cgroup/test.slice/app.scope/cpuset.cpus.effective',
                'cgroup_cpuset_effective_limited'},
        },
        expected = 5,
    })
end

g.test_get_cpu_count_v1 = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_count',
        cgroup_path_file = 'proc_self_cgroup_v1_cpu',
        extra_files = {
            {'/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_quota_us',
                'cgroup_v1_cpu_quota'},
            {'/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpu.cfs_period_us',
                'cgroup_v1_cpu_period'},
            {'/sys/fs/cgroup/cpuset/docker/abc/cpuset.cpus.effective',
                'cgroup_cpuset_effective_limited'},
        },
        expected = 1.5,
    })
end

g.test_get_cpu_time_v2 = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_time',
        cgroup_path_file = 'proc_self_cgroup_v2_nested',
        extra_files = {
            {'/sys/fs/cgroup/test.slice/app.scope/cpu.stat', 'cgroup_v2_cpu_stat'},
        },
        expected = 25,
    })
end

g.test_get_cpu_time_v1 = function(cg)
    check_cpu_metric(cg, {
        method = 'get_cpu_time',
        cgroup_path_file = 'proc_self_cgroup_v1_cpu',
        extra_files = {
            {'/sys/fs/cgroup/cpu,cpuacct/docker/abc/cpuacct.usage',
                'cgroup_v1_cpuacct_usage'},
        },
        expected = 25,
    })
end

local function check_memory_limit(cg, opts)
    cg.server:exec(function(params)
        local psutils_mock = require('test.psutils_linux_test_payload')
        local psutils_linux = require('metrics.psutils.psutils_linux')

        local originals = {}
        local function set_file(path, fixture)
            if fixture == nil then
                return
            end
            if originals[path] == nil then
                originals[path] = {value = psutils_mock.files[path]}
            end
            psutils_mock.files[path] = psutils_mock[fixture]
        end

        set_file('/sys/fs/cgroup/memory.max', params.cgroup_file)
        set_file('/proc/meminfo', params.meminfo_file)
        set_file('/proc/self/cgroup', params.cgroup_path_file)
        for _, entry in ipairs(params.extra_files or {}) do
            set_file(entry[1], entry[2])
        end

        local ok, err = pcall(function()
            t.assert_equals(psutils_linux.get_memory_limit(), params.expected)
        end)

        for path, original in pairs(originals) do
            psutils_mock.files[path] = original.value
        end
        if not ok then
            error(err)
        end
    end, {opts})
end

g.test_get_memory_cgroup_max = function(cg)
    check_memory_limit(cg, {cgroup_file = 'cgroup_memory_max', expected = 16036452*1024})
end

g.test_get_memory_cgroup_max_limited = function(cg)
    check_memory_limit(cg, {cgroup_file = 'cgroup_memory_max_limited', expected = 2147483648})
end

g.test_get_memory_cgroup_invalid = function(cg)
    check_memory_limit(cg, {cgroup_file = 'cgroup_memory_max_invalid', expected = 16036452*1024})
end

g.test_get_memory_cgroup_capped_by_host = function(cg)
    check_memory_limit(cg, {cgroup_file = 'cgroup_memory_max_large', expected = 16036452*1024})
end

g.test_get_memory_cgroup_v2_nested = function(cg)
    check_memory_limit(cg, {
        cgroup_path_file = 'proc_self_cgroup_v2_nested',
        extra_files = {
            {'/sys/fs/cgroup/test.slice/app.scope/memory.max', 'cgroup_memory_max_4gb'},
            {'/sys/fs/cgroup/test.slice/memory.max', 'cgroup_memory_max_limited'},
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_v1 = function(cg)
    check_memory_limit(cg, {
        cgroup_path_file = 'proc_self_cgroup_v1',
        extra_files = {
            {'/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes',
                'cgroup_v1_limit_bytes_limited'},
            {'/sys/fs/cgroup/memory/docker/memory.limit_in_bytes',
                'cgroup_v1_limit_bytes_unlimited'},
            {'/sys/fs/cgroup/memory/memory.limit_in_bytes',
                'cgroup_v1_limit_bytes_unlimited'},
        },
        expected = 2147483648,
    })
end

g.test_get_memory_cgroup_v1_hierarchical = function(cg)
    check_memory_limit(cg, {
        cgroup_path_file = 'proc_self_cgroup_v1',
        extra_files = {
            {'/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes',
                'cgroup_v1_limit_bytes_unlimited'},
            {'/sys/fs/cgroup/memory/docker/abc/memory.stat',
                'cgroup_v1_memory_stat_hierarchical'},
        },
        expected = 1073741824,
    })
end

g.test_get_memory_cgroup_v1_unlimited = function(cg)
    check_memory_limit(cg, {
        cgroup_path_file = 'proc_self_cgroup_v1',
        meminfo_file = 'proc_meminfo_no_total',
        extra_files = {
            {'/sys/fs/cgroup/memory/docker/abc/memory.limit_in_bytes',
                'cgroup_v1_limit_bytes_unlimited'},
        },
        expected = nil,
    })
end

g.test_get_memory_meminfo_no_total = function(cg)
    check_memory_limit(cg, {
        cgroup_file = 'cgroup_memory_max',
        meminfo_file = 'proc_meminfo_no_total',
        expected = nil,
    })
end

g.test_get_memory_meminfo_no_total_cgroup_limited = function(cg)
    check_memory_limit(cg, {
        cgroup_file = 'cgroup_memory_max_limited',
        meminfo_file = 'proc_meminfo_no_total',
        expected = 2147483648,
    })
end
