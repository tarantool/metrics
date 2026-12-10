-- Linux is the only supported platform
if jit.os ~= 'Linux' then
    return { update = function() end }
end

local utils = require('metrics.utils')
local psutils = require('metrics.psutils.psutils_linux')

local collectors_list = {}

local function update_memory_metrics()
    collectors_list.host_memory = utils.set_gauge('host_memory',
        'The total memory size on a host or in a container',
        psutils.get_host_memory(), nil, nil, {default = true})
end

local function clear_memory_metrics()
    utils.delete_collectors(collectors_list)
end

return {
    update = update_memory_metrics,
    list = collectors_list,
    clear = clear_memory_metrics,
}
