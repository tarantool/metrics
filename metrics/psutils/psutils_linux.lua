local fio = require('fio')
local string = require('string')
local ffi = require('ffi')
local log = require('log')

local get_nprocs_conf = function() end
local get_page_size = function() return 4096 end
if jit.os == 'Linux' then
    ffi.cdef[[
        int get_nprocs_conf(void);
        int getpagesize(void);
    ]]
    get_nprocs_conf = ffi.C.get_nprocs_conf
    get_page_size = ffi.C.getpagesize
end

local page_size = get_page_size()

local function read_file(path)
    local fh, err = fio.open(path, 'O_RDONLY')
    if err ~= nil then
        log.verbose('file %s open error: %s', path, tostring(err))
        return nil
    end

    local content, read_err = fh:read(8192)
    fh:close()
    if content == nil then
        log.verbose('file %s read error: %s', path, tostring(read_err))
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

local function get_cgroup_paths()
    local content = read_file('/proc/self/cgroup')
    local paths = {}
    if content == nil then
        return paths
    end

    for line in string.gmatch(content, '[^\r\n]+') do
        local hierarchy, controllers, path = line:match('^([^:]+):([^:]*):(.*)$')

        if hierarchy ~= nil then
            if hierarchy == '0' and controllers == '' then
                paths.v2 = path ~= '' and path or '/'
            elseif controllers ~= '' then
                for controller in string.gmatch(controllers, '[^,]+') do
                    if controller == 'memory' then
                        paths.v1 = path ~= '' and path or '/'
                    end
                end
            end
        end
    end

    return paths
end

local function cgroup_dirs(prefix, sub_path)
    local dirs = {}
    if sub_path == nil or sub_path == '' then
        sub_path = '/'
    elseif sub_path:sub(1, 1) ~= '/' then
        sub_path = '/' .. sub_path
    end

    while true do
        if sub_path == '/' then
            table.insert(dirs, prefix)
            break
        end
        table.insert(dirs, prefix .. sub_path)

        sub_path = sub_path:match('^(.*)/[^/]+$') or '/'
        if sub_path == '' then
            sub_path = '/'
        end
    end

    return dirs
end

local function normalize_cgroup_v1_limit(limit)
    local no_limit = 2^63 - page_size

    if limit <= 0 or limit >= no_limit then
        return nil
    end

    return limit
end

local function get_cgroup_limit(dirs, file_name, normalize)
    local min_limit = nil
    for _, dir in ipairs(dirs) do
        local path = dir .. '/' .. file_name
        local content = read_file(path)

        if content ~= nil then
            local value = content:match('^%s*(.-)%s*$')

            if value ~= '' and value ~= 'max' then
                local limit = tonumber(value)

                if limit ~= nil then
                    if normalize ~= nil then
                        limit = normalize(limit)
                    end
                    if limit ~= nil and limit > 0 and
                            (min_limit == nil or limit < min_limit) then
                        min_limit = limit
                    end
                else
                    log.verbose('failed to parse %s from %s', file_name, path)
                end
            end
        end
    end

    return min_limit
end

local function get_cgroup_memory_limit(paths)
    if paths.v1 ~= nil then
        local limit = get_cgroup_limit(
            cgroup_dirs('/sys/fs/cgroup/memory', paths.v1),
            'memory.limit_in_bytes',
            normalize_cgroup_v1_limit)
        if limit ~= nil then
            return limit
        end
    end

    if paths.v2 ~= nil then
        local limit = get_cgroup_limit(
            cgroup_dirs('/sys/fs/cgroup', paths.v2),
            'memory.max')
        if limit ~= nil then
            return limit
        end
    end

    return nil
end

local function get_hierarchical_memory_limit(paths)
    if paths.v1 == nil then
        return nil
    end

    local min_limit = nil
    for _, dir in ipairs(cgroup_dirs('/sys/fs/cgroup/memory', paths.v1)) do
        local content = read_file(dir .. '/memory.stat')

        if content ~= nil then
            local value = content:match('hierarchical_memory_limit%s+(%d+)')
            local limit = tonumber(value)

            if limit ~= nil then
                limit = normalize_cgroup_v1_limit(limit)
                if limit ~= nil and (min_limit == nil or limit < min_limit) then
                    min_limit = limit
                end
            end
        end
    end

    return min_limit
end

local function get_meminfo_total()
    local content = read_file('/proc/meminfo')
    if content == nil then
        return nil
    end

    local mem_kb = tonumber(content:match("MemTotal:%s+(%d+)"))
    if mem_kb == nil then
        log.verbose('failed to parse MemTotal from /proc/meminfo')
        return nil
    end

    return mem_kb*1024
end

local function get_memory_limit()
    local paths = get_cgroup_paths()
    local total = get_meminfo_total()
    local limit = get_cgroup_memory_limit(paths)

    if limit == nil or (total ~= nil and limit > total) then
        local hierarchical_limit = get_hierarchical_memory_limit(paths)
        if hierarchical_limit ~= nil then
            limit = hierarchical_limit
        end
    end

    if limit ~= nil and (total == nil or limit <= total) then
        return limit
    end

    return total
end

return {
    get_cpu_time = get_cpu_time,
    get_process_cpu_time = get_process_cpu_time,
    get_process_stats = get_process_stats,
    get_cpu_count = get_nprocs_conf,
    get_page_size = get_page_size,
    get_memory_limit = get_memory_limit,
}
