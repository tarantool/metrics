-- Based on https://github.com/tarantool/crud/blob/73bf5bf9353f9b9ee69c95bb14c610be8f2daeac/crud/cfg.lua

local checks = require('checks')

local metrics_api = require('metrics.api')
local const = require('metrics.const')
local stash = require('metrics.stash')
local metrics_tarantool = require('metrics.tarantool')

-- Split a metrics.cfg include/exclude side into two parts: built-in metric
-- groups for metrics.tarantool and custom selectors for the registry filter.
---@param values string|table|nil
---@param default_value string|table
---@param empty_default string|table
---@param empty_selectors string|table
---@param enable_selector_groups boolean
---@return string|table
---@return string|table
local function split_metric_groups_and_selectors(values, default_value,
                                                 empty_default,
                                                 empty_selectors,
                                                 enable_selector_groups)
    values = values or default_value

    if type(values) == 'string' then
        return values, values
    end

    -- Built-in metric groups are handled by metrics.tarantool, while unknown
    -- values are treated as custom selectors and passed to the registry filter.
    local default_metrics = {}
    local custom_selectors = {}
    local group_selectors = {}
    for _, value in ipairs(values) do
        if value == const.ALL then
            table.insert(default_metrics, value)
            return default_metrics, const.ALL
        elseif metrics_tarantool.is_default_metric(value) then
            table.insert(default_metrics, value)
            if value == 'failover' then
                table.insert(group_selectors, {selector = value})
            end
        else
            table.insert(custom_selectors, {selector = value})
            if enable_selector_groups and value:startswith('failover.') then
                table.insert(default_metrics, 'failover')
            end
        end
    end

    -- Include failover in the registry filter even when it is the only group.
    -- For excludes, append group selectors to existing named filters.
    if enable_selector_groups or next(custom_selectors) ~= nil then
        for _, selector in ipairs(group_selectors) do
            table.insert(custom_selectors, selector)
        end
    end

    if next(default_metrics) == nil and next(custom_selectors) == nil then
        return empty_default, empty_selectors
    end

    if next(default_metrics) == nil then
        return empty_default, custom_selectors
    end

    if next(custom_selectors) == nil then
        return default_metrics, empty_selectors
    end

    return default_metrics, custom_selectors
end

---@param cfg table
---@return table
local function set_defaults_if_empty(cfg)
    if cfg.include == nil then
        cfg.include = const.ALL
    end

    if cfg.exclude == nil then
        cfg.exclude = {}
    end

    if cfg.labels == nil then
        cfg.labels = {}
    end

    if cfg.ev_loop_threshold == nil then
        cfg.ev_loop_threshold = const.EV_LOOP_THRESHOLD
    end

    return cfg
end

---@param cfg table
---@param opts {include?: string|table, exclude?: table, labels?: table, ev_loop_threshold?: number}
---@return any
local function configure(cfg, opts)
    if opts.include == nil then
        opts.include = cfg.include
    end

    if opts.exclude == nil then
        opts.exclude = cfg.exclude
    end

    if opts.labels == nil then
        opts.labels = cfg.labels
    end

    if opts.ev_loop_threshold == nil then
        opts.ev_loop_threshold = cfg.ev_loop_threshold
    end


    local default_include, selector_include =
        split_metric_groups_and_selectors(opts.include, const.ALL, const.NONE,
                                          const.ALL, true)
    local default_exclude, selector_exclude =
        split_metric_groups_and_selectors(opts.exclude, {}, {}, {}, false)

    metrics_tarantool.enable_v2(default_include, default_exclude)
    metrics_api.set_filter(selector_include, selector_exclude)
    metrics_api.set_global_labels(opts.labels)

    rawset(cfg, 'include', opts.include)
    rawset(cfg, 'exclude', opts.exclude)
    rawset(cfg, 'labels', opts.labels)
    rawset(cfg, 'ev_loop_threshold', opts.ev_loop_threshold)
end

local _cfg = set_defaults_if_empty(stash.get(stash.name.cfg))
local _cfg_internal = stash.get(stash.name.cfg_internal)

if _cfg_internal.initialized then
    configure(_cfg, {})
end

--- Entrypoint to setup the module.
---@param self table
---@param opts? {include?: string|table, exclude?: table, labels?: metrics.label_pairs, ev_loop_threshold?: number}
---@return table
local function __call(self, opts)
    checks('table', {
        include = '?string|table',
        exclude = '?table',
        labels = '?table',
        ev_loop_threshold = '?number',
    })

    opts = table.deepcopy(opts) or {}

    if opts.ev_loop_threshold ~= nil and
       (opts.ev_loop_threshold ~= opts.ev_loop_threshold or
        opts.ev_loop_threshold <= 0) then
        error('ev_loop_threshold must be a positive number')
    end

    configure(_cfg, opts)

    _cfg_internal.initialized = true

    return self
end

---@param key string
---@return any
local function __index(_, key)
    if _cfg_internal.initialized then
        return _cfg[key]
    else
        error('Call metrics.cfg{} first')
    end
end

local function __newindex()
    error('Use metrics.cfg{} instead')
end

return {
    -- Iterating through `metrics.cfg` with pairs is not supported yet.
    cfg = setmetatable({}, {
        __index = __index,
        __newindex = __newindex,
        __call = __call,
        __serialize = function() return _cfg end
    }),
}
