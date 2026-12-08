-- ============================================================================
-- PolicySystem.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100008/PolicySystem.lua（随包发布的官方模组），这里只做转发。
--
-- 两层兜底：
--   1. 模组目录被删 → pcall 失败 → 走下面的中性值表
--   2. 模组存在但开关关掉 → 模块自己返回它的 makeDisabled()（同样有中性值）
--
-- 中性值不能是 nil：调用方会拿返回值做加减乘除。
--   `local x = 0 + nil` 直接崩，`base * nil` 会把整笔税收算成 0。
-- 每个值的语义都对照过 mods/ 里的真实实现：
--   乘法类（getXxxModifier）→ 1.0      加法类（xxxBonus）→ 0
--   getMood/getOrder → 60（考课拿它判酷吏，0 会把所有人判成酷吏）
--   多返回值按真实顺序给齐（如 canManage 返回 ok, reason, payer）
-- ============================================================================

local ok, mod = pcall(require, "100008.PolicySystem")
if ok and type(mod) == "table" then
    return mod
end

print("[PolicySystem] 模组 100008 缺失或加载失败 → 空代理模式（政策不可用）")
print("[PolicySystem]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
proxy.activateReform = function() return false, "政策模组未启用" end
proxy.axisOptionText = function() return "" end
proxy.findAxis = function() return nil end
proxy.getAxisIndex = function() return 1 end
proxy.getAxisOption = function() return nil end
proxy.getDefenseModifier = function() return 1.0 end
proxy.getDiploModifier = function() return 0 end
proxy.getFoodModifier = function() return 1.0 end
proxy.getGoldModifier = function() return 1.0 end
proxy.getMilitaryModifier = function() return 1.0 end
proxy.getPopGrowthModifier = function() return 1.0 end
proxy.getRecruitModifier = function() return 1.0 end
proxy.getReformState = function() return "unknown" end
proxy.getStabilityDelta = function() return 0 end
proxy.isReformKnown = function() return false end
proxy.leanOf = function() return 0 end
proxy.processMonthly = function() return nil end
proxy.setAxis = function() return false, "政策模组未启用" end
proxy.unlockReform = function() return false end

-- 未登记的字段返回 nil（调用方必须判空）。
-- 新增跨模块调用时请把该函数补进上面那张表，否则关掉模组会崩。
local fallback = setmetatable({}, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
return setmetatable(proxy, { __index = fallback })
