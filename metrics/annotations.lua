---@type metrics.registry
local registry = {}

---@class metrics.http_middleware
---@field build_default_collector fun(type_name?: string, name?: string, help?: string): metrics.collector Register and return a collector for the middleware.
---@field configure_default_collector fun(...: any) Register a collector for the middleware and set it as default.
---@field get_default_collector fun(): metrics.collector Get the default collector.
---@field set_default_collector fun(collector?: metrics.collector) Set the default collector.
---@field v1 fun(handler: function, collector?: metrics.collector): function Latency measuring wrap-up for the HTTP 1.x handler.
local http_middleware = {}

---The `metrics` module provides the ability to collect and expose
---Tarantool metrics: counters, gauges, histograms and summaries.
---
---See the module documentation for the overview, collector
---descriptions, examples and the custom plugin guide.

local metrics = {
    registry = registry,
    http_middleware = http_middleware,
}

---Entrypoint to setup the module.
---
---@param opts {include?: string|table, exclude?: table, labels?: metrics.label_pairs}?
---@return table
function metrics.cfg(opts) end

---Collect observations from each collector.
---
---@param opts {invoke_callbacks?: boolean, default_only?: boolean}?
---@return metrics.observation[]
function metrics.collect(opts) end

---List all collectors in the registry.
---
---@return table<string, metrics.collector>
function metrics.collectors() end

---Register a new counter.
---
---@param name string
---@param help string?
---@param metainfo metrics.metainfo?
---@param label_keys string[]?
---@return metrics.collector.counter
function metrics.counter(name, help, metainfo, label_keys) end

---Enable default metrics.
---
---@param include string|table?
---@param exclude table?
---@return any
function metrics.enable_default_metrics(include, exclude) end

---Register a new gauge.
---
---@param name string
---@param help string?
---@param metainfo metrics.metainfo?
---@param label_keys string[]?
---@return metrics.collector.gauge
function metrics.gauge(name, help, metainfo, label_keys) end

---Register a new histogram.
---
---@param name string
---@param help string?
---@param buckets number[]?
---@param metainfo metrics.metainfo?
---@return metrics.collector.histogram
function metrics.histogram(name, help, buckets, metainfo) end

---Invoke all registered callbacks.
---
---@return any
function metrics.invoke_callbacks() end

---Register a callback that is called right before metric collection.
---
---@param callback function
---@param metainfo metrics.metainfo?
---@return any
function metrics.register_callback(callback, metainfo) end

---Set global labels applied to every observation.
---
---@param label_pairs metrics.label_pairs?
---@return any
function metrics.set_global_labels(label_pairs) end

---Register a new summary.
---
---@param name string
---@param help string?
---@param objectives table<number, number>?
---@param params {age_buckets_count?: number, max_age_time?: number}?
---@param metainfo metrics.metainfo?
---@return metrics.collector.summary
function metrics.summary(name, help, objectives, params, metainfo) end

---Unregister a callback.
---
---@param callback function
---@return any
function metrics.unregister_callback(callback) end

return metrics
