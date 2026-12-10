local fio = require('fio')
local string = require('string')
local ffi = require('ffi')
local log = require('log')

local get_nprocs_conf = function() end
if jit.os == 'Linux' then
    ffi.cdef[[
        int get_nprocs_conf(void);
    ]]
    get_nprocs_conf = ffi.C.get_nprocs_conf
end

local function read_file(path)
    local fh, err = fio.open(path, 'O_RDONLY')
    if err ~= nil then
        log.verbose('file %s open error: %s', path, tostring(err))
        return nil
    end

    local content = fh:read(8192)
    fh:close()
    if content == nil then
        log.verbose('file %s read error', path)
        return nil
    end

    return content
end

local function get_cpu_time()
    local stats_raw = read_file('/proc/stat')
    if stats_raw == nil or #stats_raw == 0 then
        return nil
    end

    local stats = string.split(stats_raw, '\n')
    local cpu_times = string.split(stats[1])

    local sum = 0.0
    for i, cpu_time in ipairs(cpu_times) do
        if i > 1 then
            sum = sum + tonumber(cpu_time)
        end
    end

    return sum
end

local function parse_process_stat(path)
    local s = read_file(path)
    if s == nil or #s == 0 then
        return nil
    end

    local stats = string.split(s)
    return {
        pid = tonumber(stats[1]),
        comm = stats[2]:gsub('[()]', ''), -- strip spaces
        utime = tonumber(stats[14]),
        stime = tonumber(stats[15]),
        vsize = tonumber(stats[23]),
        rss = tonumber(stats[24]),
    }
end

local function get_process_cpu_time()
    local task_path = '/proc/self/task'
    local threads = fio.listdir(task_path)
    local thread_time = {}
    for i, thread_pid in ipairs(threads) do
        thread_time[i] = parse_process_stat(task_path .. '/' .. thread_pid .. '/stat')
    end

    return thread_time
end

local function get_process_stats()
    return parse_process_stat('/proc/self/stat')
end

local function get_cgroup_memory_limit()
    local content = read_file('/sys/fs/cgroup/memory.max')
    if content == nil then
        return nil
    end

    local value = content:match('^%s*(.-)%s*$')
    if value == 'max' or value == '' then
        return nil
    end

    return tonumber(value)
end

local function get_meminfo_total()
    local content = read_file('/proc/meminfo')
    if content == nil then
        return nil
    end

    local mem_kb = content:match("MemTotal:%s+(%d+)")
    return tonumber(mem_kb)*1024
end

local function get_host_memory()
    local limit = get_cgroup_memory_limit()
    if limit ~= nil then
        return limit
    end

    return get_meminfo_total()
end

return {
    get_cpu_time = get_cpu_time,
    get_process_cpu_time = get_process_cpu_time,
    get_process_stats = get_process_stats,
    get_cpu_count = get_nprocs_conf,
    get_host_memory = get_host_memory,
}
