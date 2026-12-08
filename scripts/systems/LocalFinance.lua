-- ============================================================================
-- LocalFinance.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100007/LocalFinance.lua（人物与官制模组）。
--
-- 重要：它是**付款中枢**，建筑/治安/职业都靠它扣钱。
--   所以这里的中性值必须让"能付款"变成一个明确的失败，而不是静默成功 —
--   否则建筑会以为付过钱了，凭空白得一座建筑。
--
-- 另：模组存在但人物开关关掉时，模块自己的 lazy 逻辑会让 payment() 回退到国库
--   （见 mods/100007/LocalFinance.lua 的 localOfficerOn），那条路是正常的。
--   这里只处理"模组目录整个被删掉"这一种。
-- ============================================================================

local ok, mod = pcall(require, "100007.LocalFinance")
if ok and type(mod) == "table" then
    return mod
end

print("[LocalFinance] 模组 100007 缺失或加载失败 → 空代理模式（无任何付款能力）")
print("[LocalFinance]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end

local function noMoney() return false, "财政模组未启用，无法付款" end

proxy.ensure = function() return nil end
proxy.appoint = noMoney
proxy.dismiss = noMoney
proxy.transfer = noMoney
proxy.select = noMoney
proxy.appointment = function() return nil end
proxy.authorize = noMoney
proxy.debit = noMoney
proxy.credit = function() return false end
proxy.payment = function() return false end
proxy.reconcile = function() return 0 end
proxy.resolve = function() return nil end
proxy.current = function() return nil end
proxy.available = function() return 0 end
proxy.scope = function() return {} end
proxy.governorTaxBonus = function() return 1.0 end
proxy.beginBatch = function() return nil end
proxy.endBatch = function() return nil end

-- 未登记的字段返回 nil（调用方必须判空）。
return setmetatable(proxy, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
