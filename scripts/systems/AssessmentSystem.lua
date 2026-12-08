-- ============================================================================
-- AssessmentSystem.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100007/AssessmentSystem.lua（人物与官制模组）。
-- 模组缺失时降级为空代理，游戏照常启动。
-- ============================================================================

local ok, mod = pcall(require, "100007.AssessmentSystem")
if ok and type(mod) == "table" then
    return mod
end

print("[AssessmentSystem] ⚠️ 模组 100007 缺失 → 空代理模式（人物功能不可用）")
print("[AssessmentSystem]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
proxy.list = function() return {} end
proxy.get = function() return nil end
proxy.find = function() return nil end
return setmetatable(proxy, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
