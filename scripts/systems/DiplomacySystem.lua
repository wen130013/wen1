-- ============================================================================
-- DiplomacySystem.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100015/DiplomacySystem.lua（随包发布的官方模组），这里只做转发。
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

local ok, mod = pcall(require, "100015.DiplomacySystem")
if ok and type(mod) == "table" then
    return mod
end

print("[DiplomacySystem] 模组 100015 缺失或加载失败 → 空代理模式（外交不可用）")
print("[DiplomacySystem]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
proxy.breakAlliance = function() return false, "外交与密谋模组未启用" end
proxy.canDeclareWar = function() return false end
proxy.canFormAlliance = function() return false end
proxy.declareWar = function() return false, "外交与密谋模组未启用" end
proxy.formAlliance = function() return false, "外交与密谋模组未启用" end
proxy.getAliveFactions = function() return {} end
proxy.getAllies = function() return {} end
proxy.getEnemies = function() return {} end
proxy.getRelationRecord = function() return nil end
proxy.getRelationValue = function() return 0 end
proxy.getStrength = function() return 0 end
proxy.improveRelation = function() return false, "外交与密谋模组未启用" end
proxy.isAllianceEnabled = function() return false end
proxy.isAlly = function() return false end
proxy.isAtWar = function() return false end
proxy.preparePeaceOffer = function() return nil end
proxy.processMonthlyDiplomacy = function() return nil end
proxy.proposePeace = function() return false, "外交与密谋模组未启用" end
proxy.respondPendingPeace = function() return nil end
proxy.submitPeace = function() return false, "外交与密谋模组未启用" end

-- 未登记的字段返回 nil（调用方必须判空）。
-- 新增跨模块调用时请把该函数补进上面那张表，否则关掉模组会崩。
local fallback = setmetatable({}, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
return setmetatable(proxy, { __index = fallback })
