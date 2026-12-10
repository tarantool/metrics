local payload_dir = debug.sourcedir()
local proc_meminfo = payload_dir .. '/proc_meminfo'
local proc_meminfo_no_total = payload_dir .. '/proc_meminfo_no_total'
local proc_self_cgroup_v2 = payload_dir .. '/proc_self_cgroup_v2'
local proc_self_cgroup_v2_nested = payload_dir .. '/proc_self_cgroup_v2_nested'
local proc_self_cgroup_v1 = payload_dir .. '/proc_self_cgroup_v1'
local cgroup_memory_max = payload_dir .. '/cgroup_memory_max'
local cgroup_memory_max_limited = payload_dir .. '/cgroup_memory_max_limited'
local cgroup_memory_max_invalid = payload_dir .. '/cgroup_memory_max_invalid'
local cgroup_memory_max_4gb = payload_dir .. '/cgroup_memory_max_4gb'
local cgroup_memory_max_large = payload_dir .. '/cgroup_memory_max_large'
local cgroup_v1_limit_bytes_limited = payload_dir .. '/cgroup_v1_limit_bytes_limited'
local cgroup_v1_limit_bytes_unlimited = payload_dir .. '/cgroup_v1_limit_bytes_unlimited'
local cgroup_v1_memory_stat_hierarchical = payload_dir .. '/cgroup_v1_memory_stat_hierarchical'
local stat_file_path = payload_dir .. '/proc_stat'
local self_stat_file_path = payload_dir .. '/proc_self_stat'
local task_dir_path = payload_dir .. '/proc_self_task'

return {
    files = {
        ['/proc/meminfo'] = proc_meminfo,
        ['/proc/self/cgroup'] = proc_self_cgroup_v2,
        ['/sys/fs/cgroup/memory.max'] = cgroup_memory_max,
        ['/proc/stat'] = stat_file_path,
        ['/proc/self/stat'] = self_stat_file_path,
        ['/proc/self/task/1/stat'] = task_dir_path .. '/1/stat',
        ['/proc/self/task/12/stat'] = task_dir_path .. '/12/stat',
        ['/proc/self/task/13/stat'] = task_dir_path .. '/13/stat',
        ['/proc/self/task/14/stat'] = task_dir_path .. '/14/stat',
    },
    proc_meminfo_no_total = proc_meminfo_no_total,
    proc_self_cgroup_v2 = proc_self_cgroup_v2,
    proc_self_cgroup_v2_nested = proc_self_cgroup_v2_nested,
    proc_self_cgroup_v1 = proc_self_cgroup_v1,
    cgroup_memory_max = cgroup_memory_max,
    cgroup_memory_max_limited = cgroup_memory_max_limited,
    cgroup_memory_max_invalid = cgroup_memory_max_invalid,
    cgroup_memory_max_4gb = cgroup_memory_max_4gb,
    cgroup_memory_max_large = cgroup_memory_max_large,
    cgroup_v1_limit_bytes_limited = cgroup_v1_limit_bytes_limited,
    cgroup_v1_limit_bytes_unlimited = cgroup_v1_limit_bytes_unlimited,
    cgroup_v1_memory_stat_hierarchical = cgroup_v1_memory_stat_hierarchical,
    task_dir_path = task_dir_path,
}
