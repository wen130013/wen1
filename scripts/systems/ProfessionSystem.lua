-- ============================================================================
-- ProfessionSystem.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100007/ProfessionSystem.lua（人物与官制模组）。
-- ⚠️ auditBonus 是**加法项**，EconomySystem 拿它做乘法，返回 nil 会崩。
--   所以空代理必须返回 0。
-- ============================================================================

local ok, mod = pcall(require, "100007.ProfessionSystem")
if ok and type(mod) == "table" then
    return mod
end

print("[ProfessionSystem] ⚠️ 模组 100007 缺失 → 空代理模式（无职业，税收不加巡查加成）")
print("[ProfessionSystem]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
proxy.auditBonus = function() return 0 end
proxy.settle = function()
    return {{ wages = 0, consumed = 0, completed = 0, tradeIncome = 0, grainConsumed = 0 }}
end
proxy.roles = function() return {{}} end
proxy.canStart = function() return false, "人物模组未启用" end
proxy.isReservedProvince = function() return false end
return setmetatable(proxy, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
