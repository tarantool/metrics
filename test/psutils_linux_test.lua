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
            return fio_impl.open(psutils_mock.files[path], mode)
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
        local expected = 138445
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

local function check_host_memory(cg, cgroup_file, expected)
    cg.server:exec(function(file, value)
        local psutils_mock = require('test.psutils_linux_test_payload')
        local psutils_linux = require('metrics.psutils.psutils_linux')

        local path = '/sys/fs/cgroup/memory.max'
        local original = psutils_mock.files[path]
        psutils_mock.files[path] = psutils_mock[file]

        local ok, err = pcall(function()
            t.assert_equals(psutils_linux.get_host_memory(), value)
        end)

        psutils_mock.files[path] = original
        if not ok then
            error(err)
        end
    end, {cgroup_file, expected})
end

g.test_get_host_memory_cgroup_max = function(cg)
    check_host_memory(cg, 'cgroup_memory_max', 16036452*1024)
end

g.test_get_host_memory_cgroup_max_limited = function(cg)
    check_host_memory(cg, 'cgroup_memory_max_limited', 2147483648)
end
