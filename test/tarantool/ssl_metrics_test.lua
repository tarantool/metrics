local clock = require('clock')
local fiber = require('fiber')
local metrics = require('metrics')
local prometheus = require('metrics.plugins.prometheus')
local ssl = require('metrics.tarantool.ssl')
local t = require('luatest')
local utils = require('test.utils')

local g = t.group('ssl_metrics')
local expiration_name = 'tnt_ssl_certificate_time_to_expire_seconds'

local function snapshot(serial)
    return {success = true, last_check = 100, files = {
        ['/configured/current.pem'] = {
            success = true, last_check = 99,
            certificates = {{
                expiration = 1000,
                cert_cn_issuer = '', cert_cn_subject = 'subject',
                serial_number_cert = serial or '123456789ABCDEF0123456789',
                valid_until = '1970-01-01T00:16:40Z',
            }},
        },
    }}
end

local function collect()
    return metrics.collect({invoke_callbacks = true})
end

local function reset()
    ssl.set_source(nil)
    metrics.clear()
end

g.before_each(function()
    reset()
    metrics.cfg({include = {'ssl'}, exclude = {}, labels = {}})
end)
g.after_each(reset)

g.test_countdown_and_exact_labels = function()
    local state = snapshot()
    ssl.set_source(function() return state end, 'i-001')
    metrics.set_global_labels({application = 'bank'})
    local time = clock.time
    local original = table.deepcopy(state)
    local gauges = {}
    local checker = {application = 'bank', cert_consumer = 'i-001'}
    local file = table.copy(checker)
    file.cert_file, file.cert_location = 'current.pem', '/configured'
    for _, now in ipairs({900, 1000, 1100}) do
        clock.time = function() return now end
        local csw = fiber.self():csw()
        local ok, observations = pcall(collect)
        clock.time = time
        t.assert(ok, tostring(observations))
        t.assert_equals(fiber.self():csw(), csw)
        local current = metrics.collectors()
        for key, gauge in pairs(gauges) do
            t.assert_is(current[key], gauge)
        end
        gauges = current
        utils.assert_observations(observations, {
            {'tnt_ssl_certificate_checker_success', 1, checker},
            {'tnt_ssl_certificate_checker_last_check_timestamp_seconds', 100, checker},
            {'tnt_ssl_certificate_check_success', 1, file},
            {'tnt_ssl_certificate_last_check_timestamp_seconds', 99, file},
            {expiration_name, 1000 - now, {
                application = 'bank', cert_consumer = 'i-001',
                cert_file = 'current.pem', cert_location = '/configured',
                cert_cn_issuer = '', cert_cn_subject = 'subject',
                serial_number_cert = '123456789ABCDEF0123456789',
                valid_until = '1970-01-01T00:16:40Z',
            }},
        })
    end
    t.assert_equals(state, original)
end

g.test_filters_cleanup_and_explicit_consumer = function()
    local state = snapshot()
    ssl.set_source(function() return state end, 'coordinator-uuid')
    metrics.set_global_labels({cert_consumer = 'explicit'})
    for _, observation in ipairs(collect()) do
        t.assert_equals(observation.label_pairs.cert_consumer, 'explicit')
    end
    metrics.set_global_labels({})
    for _, observation in ipairs(collect()) do
        t.assert_equals(observation.label_pairs.cert_consumer, 'coordinator-uuid')
    end
    metrics.cfg({include = {'ssl'}, exclude = {'ssl'}})
    t.assert_equals(collect(), {})
    t.assert_equals(ssl.list, {})
    metrics.cfg({include = {'ssl'}, exclude = {}})
    t.assert_equals(#collect(), 5)
    metrics.clear()
    metrics.cfg({include = {'ssl'}})
    t.assert_equals(#collect(), 5)
    ssl.set_source(nil)
    t.assert_equals(metrics.collect(), {})
    t.assert_equals(collect(), {})
end

g.test_restore_unregistered_gauges = function()
    local state = snapshot()
    ssl.set_source(function() return state end)
    local observations = collect()
    t.assert_equals(#observations, 5)
    for _, obs in ipairs(observations) do
        local gauge = metrics.registry:find('gauge', obs.metric_name)
        metrics.registry:unregister(gauge)
        t.assert(utils.find_metric(obs.metric_name, collect()), obs.metric_name)
    end
end

g.test_rotation_and_failure_cleanup = function()
    local state = snapshot()
    ssl.set_source(function() return state end, 'coordinator-uuid')
    collect()
    state = snapshot('2')
    local observations = collect()
    local expiration = utils.find_metric(expiration_name, observations)
    t.assert_equals(#expiration, 1)
    t.assert_equals(expiration[1].label_pairs.serial_number_cert, '2')
    state = {files = {}, success = false, last_check = 101}
    local labels = {cert_consumer = 'coordinator-uuid'}
    utils.assert_observations(collect(), {
        {'tnt_ssl_certificate_checker_success', 0, labels},
        {'tnt_ssl_certificate_checker_last_check_timestamp_seconds', 101, labels},
    })
    state = nil
    t.assert_equals(collect(), {})
end

g.test_partial_file_failure = function()
    local state = snapshot()
    state.success = false
    state.files['/configured/broken.pem'] = {
        success = false, last_check = 98, certificates = {},
    }
    ssl.set_source(function() return state end)
    local observations = collect()
    local expiration = utils.find_metric(expiration_name, observations)
    t.assert_equals(#expiration, 1)
    t.assert_equals(expiration[1].label_pairs.cert_file, 'current.pem')
    local labels = {cert_file = 'broken.pem', cert_location = '/configured'}
    t.assert_equals(utils.find_obs('tnt_ssl_certificate_check_success',
                                   labels, observations).value, 0)
    t.assert_equals(utils.find_obs('tnt_ssl_certificate_last_check_timestamp_seconds',
                                   labels, observations).value, 98)
end

g.test_incomplete_snapshot = function()
    local state = snapshot()
    ssl.set_source(function() return state end)
    local path = '/configured/current.pem'

    state.files[path].certificates[1].expiration = '1000'
    t.assert_equals(#collect(), 5)

    state = snapshot()
    state.files[path].certificates[1].expiration = 'invalid'
    t.assert_equals(#collect(), 4)

    state = snapshot()
    state.files[path].certificates[1].expiration = nil
    t.assert_equals(#collect(), 4)

    state = snapshot()
    state.files[path].certificates = nil
    t.assert_equals(#collect(), 4)

    state = {success = false, last_check = 101}
    utils.assert_observations(collect(), {
        {'tnt_ssl_certificate_checker_success', 0, {}},
        {'tnt_ssl_certificate_checker_last_check_timestamp_seconds', 101, {}},
    })
end

g.test_source_attachment_does_not_enable_and_no_source_is_empty = function()
    t.assert_equals(collect(), {})
    metrics.cfg({include = 'none'})
    ssl.set_source(snapshot, 'i-001')
    t.assert_equals(collect(), {})
    metrics.cfg({include = {'ssl'}})
    t.assert_equals(#collect(), 5)
    ssl.set_source(function() return nil end)
    t.assert_equals(metrics.collect(), {})
    t.assert_equals(collect(), {})
end

g.test_prometheus_contract = function()
    local app = metrics.gauge('certificate_time_to_expire', nil, nil, {'cert_file'})
    app:set(60, {cert_file = 'app.pem'})
    ssl.set_source(snapshot, 'i-001')
    prometheus.collect_http()
    local response = prometheus.collect_http()
    t.assert_equals(response.status, 200)
    local output = response.body
    t.assert_str_contains(output, '# HELP ' .. expiration_name .. ' ' ..
                          'Time in seconds until SSL certificate expires')
    t.assert_str_contains(output, '# TYPE ' .. expiration_name .. ' gauge')
    t.assert_str_contains(output, 'certificate_time_to_expire{cert_file="app.pem"} 60')
end
