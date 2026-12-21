---@class metrics.const
---@field INF number
---@field NAN number
---@field ALL string
---@field NONE string
---@field EV_LOOP_THRESHOLD number
return {
    INF = math.huge,
    NAN = math.huge * 0,

    ALL = 'all',
    NONE = 'none',

    EV_LOOP_THRESHOLD = 200,
}
