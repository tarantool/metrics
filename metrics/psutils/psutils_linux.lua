local fio = require('fio')
local string = require('string')
local ffi = require('ffi')
local log = require('log')

local C = ffi.C

if jit.os == 'Linux' then
    ffi.cdef[[
        int get_nprocs_conf(void);
        int getpagesize(void);
        long sysconf(int name);
    ]]
end

local function get_nprocs_conf()
    if jit.os ~= 'Linux' then
        return nil
    end

    return C.get_nprocs_conf()
end

local function get_page_size()
    if jit.os ~= 'Linux' then
        return 4096
    end

    return C.getpagesize()
end

local page_size = get_page_size()

-- _SC_CLK_TCK on Linux.
local clock_ticks = 100
if jit.os == 'Linux' then
    local ticks = tonumber(C.sysconf(2))
    if ticks ~= nil and ticks > 0 then
        clock_ticks = ticks
    end
end

local function read_file(path)
    local fh, err = fio.open(path, 'O_RDONLY')
    if err ~= nil then
        log.verbose('file %s open error: %s', path, tostring(err))
        return nil
    end

    local chunks = {}
    while true do
        local chunk, read_err = fh:read(8192)
        if chunk == nil then
            fh:close()
            log.verbose('file %s read error: %s', path, tostring(read_err))
            return nil
        end
        if chunk == '' then
            break
        end
        table.insert(chunks, chunk)
    end
    fh:close()

    return table.concat(chunks)
end

local function read_number_file(path)
    local content = read_file(path)
    if content == nil then
        return nil
    end

    return tonumber(content:match('^%s*(.-)%s*$'))
end

local function get_host_cpu_times()
    local stats_raw = read_file('/proc/stat')
    if stats_raw == nil or #stats_raw == 0 then
        return nil
    end

    local stats = string.split(stats_raw, '\n')
    return string.split(stats[1])
end

local function get_host_cpu_time()
    local cpu_times = get_host_cpu_times()
    if cpu_times == nil then
        return nil
    end

    local sum = 0.0
    for i, cpu_time in ipairs(cpu_times) do
        if i > 1 then
            sum = sum + tonumber(cpu_time)
        end
    end

    return sum
end

local function get_host_cpu_busy_time()
    local cpu_times = get_host_cpu_times()
    if cpu_times == nil then
        return nil
    end

    -- The fields are: user, nice, system, idle, iowait, irq, softirq,
    -- steal, guest, guest_nice. Idle and iowait are skipped to report the
    -- busy CPU time only, matching the cgroup CPU time semantics. Guest
    -- and guest_nice are already counted in user and nice.
    local sum = 0.0
    for i, cpu_time in ipairs(cpu_times) do
        if i > 1 and i < 10 and i ~= 5 and i ~= 6 then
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
    local paths = {v1 = {}}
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
                    paths.v1[controller] = path ~= '' and path or '/'
                end
            end
        end
    end

    return paths
end

local function unescape_mountinfo_path(path)
    return (path:gsub('\\(%d%d%d)', function(octal)
        return string.char(tonumber(octal, 8))
    end))
end

local function parse_mountinfo()
    local content = read_file('/proc/self/mountinfo')
    if content == nil then
        return nil
    end

    local mounts = {}
    for line in string.gmatch(content, '[^\r\n]+') do
        local separator = line:find(' - ', 1, true)
        if separator ~= nil then
            local head = string.split(line:sub(1, separator - 1), ' ')
            local tail = string.split(line:sub(separator + 3), ' ')
            -- Head fields: mount id, parent id, major:minor, root,
            -- mount point, mount options, optional fields.
            -- Tail fields: filesystem type, source, super options.
            if #head >= 6 and #tail >= 3 then
                local options = {}
                for option in string.gmatch(tail[3], '[^,]+') do
                    options[option] = true
                end
                table.insert(mounts, {
                    root = unescape_mountinfo_path(head[4]),
                    prefix = unescape_mountinfo_path(head[5]),
                    fstype = tail[1],
                    options = options,
                })
            end
        end
    end

    return mounts
end

-- Returns the cgroup path relative to the mount root, or nil if the cgroup
-- is not visible through the mount.
local function mount_sub_path(root, cgroup_path)
    if cgroup_path == nil then
        return nil
    end

    if #root > 1 and root:sub(-1) == '/' then
        root = root:sub(1, -2)
    end
    if cgroup_path:sub(1, 1) ~= '/' then
        cgroup_path = '/' .. cgroup_path
    end

    if root == '/' or root == '' then
        return cgroup_path
    end
    if cgroup_path == root then
        return '/'
    end
    if cgroup_path:sub(1, #root + 1) == root .. '/' then
        return cgroup_path:sub(#root + 1)
    end

    return nil
end

-- Resolves cgroup paths from /proc/self/cgroup to the filesystem locations
-- using the mount root and mount point from /proc/self/mountinfo. Returns a
-- list of {prefix, sub_path} pairs per hierarchy, where prefix is a mount
-- point and sub_path is the cgroup path relative to the mount root.
local function get_cgroup_mounts(paths)
    paths = paths or get_cgroup_paths()
    local mounts = {v1 = {}, v2 = {}}
    local mountinfo = parse_mountinfo()

    if paths.v2 ~= nil and mountinfo ~= nil then
        for _, mount in ipairs(mountinfo) do
            if mount.fstype == 'cgroup2' then
                local sub_path = mount_sub_path(mount.root, paths.v2)
                if sub_path ~= nil then
                    table.insert(mounts.v2, {
                        prefix = mount.prefix,
                        sub_path = sub_path,
                    })
                end
            end
        end
    end

    for _, controller in ipairs({'memory', 'cpu', 'cpuacct', 'cpuset'}) do
        local cgroup_path = paths.v1[controller]
        if cgroup_path ~= nil and mountinfo ~= nil then
            for _, mount in ipairs(mountinfo) do
                if mount.fstype == 'cgroup' and mount.options[controller] then
                    local sub_path = mount_sub_path(mount.root, cgroup_path)
                    if sub_path ~= nil then
                        mounts.v1[controller] = mounts.v1[controller] or {}
                        table.insert(mounts.v1[controller], {
                            prefix = mount.prefix,
                            sub_path = sub_path,
                        })
                    end
                end
            end
        end
    end

    return mounts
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

local function get_cgroup_memory_limit(mounts)
    for _, mount in ipairs(mounts.v1.memory or {}) do
        local limit = get_cgroup_limit(
            cgroup_dirs(mount.prefix, mount.sub_path),
            'memory.limit_in_bytes',
            normalize_cgroup_v1_limit)
        if limit ~= nil then
            return limit
        end
    end

    for _, mount in ipairs(mounts.v2) do
        local limit = get_cgroup_limit(
            cgroup_dirs(mount.prefix, mount.sub_path),
            'memory.max')
        if limit ~= nil then
            return limit
        end
    end

    return nil
end

local function get_hierarchical_memory_limit(mounts)
    local min_limit = nil
    for _, mount in ipairs(mounts.v1.memory or {}) do
        for _, dir in ipairs(cgroup_dirs(mount.prefix, mount.sub_path)) do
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
    local mounts = get_cgroup_mounts()
    local total = get_meminfo_total()
    local limit = get_cgroup_memory_limit(mounts)
    local hierarchical_limit = get_hierarchical_memory_limit(mounts)

    if hierarchical_limit ~= nil and
            (limit == nil or hierarchical_limit < limit) then
        limit = hierarchical_limit
    end

    if limit ~= nil and (total == nil or limit <= total) then
        return limit
    end

    return total
end

local function count_cpu_list(value)
    if value == nil or value == '' then
        return nil
    end

    local count = 0
    for range in string.gmatch(value, '[^,]+') do
        local from, to = range:match('^(%d+)%-(%d+)$')

        if from ~= nil then
            count = count + (tonumber(to) - tonumber(from) + 1)
        elseif range:match('^%d+$') then
            count = count + 1
        else
            log.verbose('failed to parse cpu list %s', value)
            return nil
        end
    end

    return count
end

-- /proc/self/status reports the affinity of the main thread only; the WAL and
-- iproto threads may have a different mask if they are pinned separately.
local function get_affinity_cpu_count()
    local content = read_file('/proc/self/status')
    if content == nil then
        return nil
    end

    local allowed = content:match('Cpus_allowed_list:[ \t]*([%d,%-]+)')

    return count_cpu_list(allowed)
end

local function get_cgroup_cpuset_count(mounts)
    local sources = {}
    for _, mount in ipairs(mounts.v1.cpuset or {}) do
        table.insert(sources, {mount.prefix, mount.sub_path, 'cpuset.effective_cpus'})
    end
    for _, mount in ipairs(mounts.v2) do
        table.insert(sources, {mount.prefix, mount.sub_path, 'cpuset.cpus.effective'})
    end

    for _, source in ipairs(sources) do
        for _, dir in ipairs(cgroup_dirs(source[1], source[2])) do
            for _, file_name in ipairs({source[3], 'cpuset.cpus'}) do
                local content = read_file(dir .. '/' .. file_name)

                if content ~= nil then
                    local count = count_cpu_list(content:match('^%s*(.-)%s*$'))
                    if count ~= nil then
                        return count
                    end
                end
            end
        end
    end

    return nil
end

local function get_cgroup_v1_cpu_quota(mounts)
    local min_cpus = nil
    for _, mount in ipairs(mounts.v1.cpu or {}) do
        for _, dir in ipairs(cgroup_dirs(mount.prefix, mount.sub_path)) do
            local quota = read_number_file(dir .. '/cpu.cfs_quota_us')
            local period = read_number_file(dir .. '/cpu.cfs_period_us')

            if quota ~= nil and period ~= nil and quota > 0 and period > 0 then
                local cpus = quota / period
                if min_cpus == nil or cpus < min_cpus then
                    min_cpus = cpus
                end
            end
        end
    end

    return min_cpus
end

local function get_cgroup_v2_cpu_quota(mounts)
    local min_cpus = nil
    for _, mount in ipairs(mounts.v2) do
        for _, dir in ipairs(cgroup_dirs(mount.prefix, mount.sub_path)) do
            local content = read_file(dir .. '/cpu.max')
            if content ~= nil then
                local quota_raw, period_raw = content:match('^%s*(%S+)%s*(%S*)')
                local period = 100000
                if period_raw ~= nil and period_raw ~= '' then
                    period = tonumber(period_raw)
                end

                local quota = tonumber(quota_raw)
                if quota_raw ~= 'max' and quota ~= nil and period ~= nil and
                        quota > 0 and period > 0 then
                    local cpus = quota / period
                    if min_cpus == nil or cpus < min_cpus then
                        min_cpus = cpus
                    end
                end
            end
        end
    end

    return min_cpus
end

local function get_cgroup_cpu_quota(mounts)
    local quota = get_cgroup_v1_cpu_quota(mounts)
    if quota ~= nil then
        return quota
    end

    return get_cgroup_v2_cpu_quota(mounts)
end

local function get_cgroup_v1_cpu_time(mounts)
    local selected = mounts.v1.cpuacct ~= nil
    for _, mount in ipairs(mounts.v1.cpuacct or {}) do
        local leaf = cgroup_dirs(mount.prefix, mount.sub_path)[1]
        local usage = read_number_file(leaf .. '/cpuacct.usage')
        if usage ~= nil and usage >= 0 then
            return usage / 1e9 * clock_ticks, true
        end
    end

    return nil, selected
end

local function get_cgroup_v2_cpu_time(mounts)
    local selected = next(mounts.v2) ~= nil
    for _, mount in ipairs(mounts.v2) do
        local leaf = cgroup_dirs(mount.prefix, mount.sub_path)[1]
        local content = read_file(leaf .. '/cpu.stat')
        if content ~= nil then
            local usage = tonumber(content:match('usage_usec%s+(%d+)'))
            if usage == nil then
                log.verbose('failed to parse usage_usec from %s/cpu.stat', leaf)
            else
                return usage / 1e6 * clock_ticks, true
            end
        end
    end

    return nil, selected
end

local function get_cpu_busy_time()
    local paths = get_cgroup_paths()
    local mounts = get_cgroup_mounts(paths)

    local cgroup_time, selected = get_cgroup_v1_cpu_time(mounts)
    if cgroup_time ~= nil then
        return cgroup_time
    end
    if selected or paths.v1.cpuacct ~= nil then
        return nil
    end

    cgroup_time, selected = get_cgroup_v2_cpu_time(mounts)
    if cgroup_time ~= nil then
        return cgroup_time
    end
    if selected or paths.v2 ~= nil then
        return nil
    end

    return get_host_cpu_busy_time()
end

local function get_cpu_time()
    return get_host_cpu_time()
end

local function get_cpu_count()
    local mounts = get_cgroup_mounts()

    local limits = {}

    local affinity = get_affinity_cpu_count()
    if affinity ~= nil then
        table.insert(limits, affinity)
    end

    local cpuset = get_cgroup_cpuset_count(mounts)
    if cpuset ~= nil then
        table.insert(limits, cpuset)
    end

    local quota = get_cgroup_cpu_quota(mounts)
    if quota ~= nil then
        if affinity == nil and cpuset == nil then
            local host_cpus = get_nprocs_conf()
            if host_cpus ~= nil and quota > host_cpus then
                quota = host_cpus
            end
        end
        table.insert(limits, quota)
    end

    if next(limits) == nil then
        return get_nprocs_conf()
    end

    local min_limit = limits[1]
    for _, limit in ipairs(limits) do
        if limit < min_limit then
            min_limit = limit
        end
    end

    return min_limit
end

return {
    get_cpu_time = get_cpu_time,
    get_cpu_busy_time = get_cpu_busy_time,
    get_process_cpu_time = get_process_cpu_time,
    get_process_stats = get_process_stats,
    get_cpu_count = get_cpu_count,
    get_page_size = get_page_size,
    get_memory_limit = get_memory_limit,
}
