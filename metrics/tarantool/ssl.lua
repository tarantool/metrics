local checks = require('checks')
local clock = require('clock')
local fio = require('fio')
local registry = require('metrics.api').registry
local stash = require('metrics.stash')
local utils = require('metrics.utils')

local state = stash.get(stash.name.ssl)
state.collectors = state.collectors or {}
local collectors = state.collectors

-- Don't retain an old inventory while the group is disabled.
local cache = setmetatable({}, {__mode = 'k'})
local metainfo = {default = true}

local function reset()
    utils.delete_collectors(collectors)
    table.clear(cache)
end

--- Attach a cached inventory without enabling the group, or detach with nil.
-- The provider must not yield or perform I/O. It returns nil until the first
-- check and publishes a new immutable snapshot after each check.
-- Both the snapshot and each entry in snapshot.files[path] contain success
-- and last_check. Each file has a certificates array, empty on failure.
-- Each certificate contains expiration, cert_cn_issuer, cert_cn_subject,
-- serial_number_cert and valid_until.
-- All timestamps are in Unix seconds.
-- An explicit global cert_consumer label overrides the default consumer.
local function set_source(snapshot_source, default_consumer)
    checks('?function', '?string')
    reset()
    state.source = snapshot_source
    state.consumer = default_consumer
end

local function gauge(name, help, value, labels)
    local g = collectors[name]
    if g ~= nil then
        return g:set(value, labels)
    end
    collectors[name] = utils.set_gauge('ssl_certificate_' .. name, help,
                                       value, labels, nil, metainfo)
end

local function refresh(snapshot, consumer)
    reset()

    local expirations = {}
    local labels = {cert_consumer = consumer}

    gauge('checker_success',
          'Whether the latest SSL certificate checker cycle succeeded',
          snapshot.success and 1 or 0, labels)
    gauge('checker_last_check_timestamp_seconds',
          'Completion time of the latest SSL certificate checker cycle',
          snapshot.last_check, labels)

    for path, file in pairs(snapshot.files or {}) do
        local file_labels = table.copy(labels)
        file_labels.cert_file = fio.basename(path)
        file_labels.cert_location = fio.dirname(path)

        gauge('check_success',
              'Whether the entire SSL certificate file check succeeded',
              file.success and 1 or 0, file_labels)
        gauge('last_check_timestamp_seconds',
              'Completion time of the latest SSL certificate file check',
              file.last_check, file_labels)

        for _, cert in ipairs(file.certificates or {}) do
            local cert_labels = table.copy(file_labels)
            cert_labels.cert_cn_issuer = cert.cert_cn_issuer
            cert_labels.cert_cn_subject = cert.cert_cn_subject
            cert_labels.serial_number_cert = cert.serial_number_cert
            cert_labels.valid_until = cert.valid_until
            expirations[cert_labels] = tonumber(cert.expiration)
        end
    end

    cache[snapshot] = {consumer = consumer, expirations = expirations}
    return cache[snapshot]
end

-- Disabling the group clears the list. metrics.clear() and unregister()
-- can remove gauges from the registry while leaving them in the list.
local function gauges_registered()
    for _, g in pairs(collectors) do
        if registry:find(g.kind, g.name) ~= g then
            return false
        end
    end
    return next(collectors) ~= nil
end

local function update()
    if state.source == nil then
        return
    end

    local snapshot = state.source()
    if snapshot == nil then
        reset()
        return
    end

    local consumer
    if registry.label_pairs.cert_consumer == nil then
        consumer = state.consumer
    end

    local cached = cache[snapshot]
    if cached == nil or cached.consumer ~= consumer or
       not gauges_registered() then
        cached = refresh(snapshot, consumer)
    end

    local now = clock.time()
    for labels, expiration in pairs(cached.expirations) do
        gauge('time_to_expire_seconds',
              'Time in seconds until SSL certificate expires',
              expiration - now, labels)
    end
end

return {set_source = set_source, update = update, list = collectors}
