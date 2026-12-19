-- Only one nginx worker. The non-yielding read/modify/write below is serialized.
-- Shared memory preserves the per-address window across nginx -s reload.
local ip = ngx.var.remote_addr
local function block(code, rule)
    ngx.ctx.flowrun_denial = rule
    ngx.log(ngx.WARN, "flowrun rule=", rule, " ip=", ip, " status=", code)
    ngx.header["X-FlowRun-Rule"] = rule
    ngx.header.content_type = "text/plain"
    ngx.status = code
    ngx.say(rule)
    return ngx.exit(code)
end
if ngx.var.allowed ~= "1" then return block(403, "ACL-01") end

local history = ngx.shared.window
local now = ngx.now()
local times = {}
for value in string.gmatch(history:get(ip) or "", "[^,]+") do
    if tonumber(value) > now - 60 then
        times[#times+1] = value
    end
end
if #times >= 10 then
    ngx.header["Retry-After"] = math.max(1, math.ceil(tonumber(times[1]) + 60 - now))
    return block(429, "10001")
end
times[#times+1] = string.format("%.3f", now)
local ok = history:safe_set(ip, table.concat(times, ","), 61)
if not ok then return block(503, "COUNTER-ERROR") end
