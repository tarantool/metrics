local payload_dir = debug.sourcedir()
local proc_meminfo = payload_dir .. '/proc_meminfo'
local cgroup_memory_max = payload_dir .. '/cgroup_memory_max'
local cgroup_memory_max_limited = payload_dir .. '/cgroup_memory_max_limited'
local stat_file_path = payload_dir .. '/proc_stat'
local self_stat_file_path = payload_dir .. '/proc_self_stat'
local task_dir_path = payload_dir .. '/proc_self_task'

return {
    files = {
        ['/proc/meminfo'] = proc_meminfo,
        ['/sys/fs/cgroup/memory.max'] = cgroup_memory_max,
        ['/proc/stat'] = stat_file_path,
        ['/proc/self/stat'] = self_stat_file_path,
        ['/proc/self/task/1/stat'] = task_dir_path .. '/1/stat',
        ['/proc/self/task/12/stat'] = task_dir_path .. '/12/stat',
        ['/proc/self/task/13/stat'] = task_dir_path .. '/13/stat',
        ['/proc/self/task/14/stat'] = task_dir_path .. '/14/stat',
    },
    cgroup_memory_max = cgroup_memory_max,
    cgroup_memory_max_limited = cgroup_memory_max_limited,
    task_dir_path = task_dir_path,
}
