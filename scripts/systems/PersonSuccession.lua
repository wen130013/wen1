-- ============================================================================
-- PersonSuccession.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100007/PersonSuccession.lua（人物与官制模组）。
-- 模组缺失时降级为空代理，游戏照常启动。
--
-- ⚠️ 中性值必须按真实签名写：
--   ensure(gs) 的真实语义是"返回一份可用的继承状态表"，
--   调用方（LeaderSystem.processYear）会直接写 `s.lastLeaderYear = year`。
--   返回 nil 会崩（真机报错：LeaderSystem:257 attempt to index a nil value）。
-- ============================================================================

local ok, mod = pcall(require, "100007.PersonSuccession")
if ok and type(mod) == "table" then
    return mod
end

print("[PersonSuccession] 模组 100007 缺失或加载失败 → 空代理模式（人物功能不可用）")
print("[PersonSuccession]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
proxy.candidates = function() return {} end
proxy.countryCandidates = function() return {} end
proxy.prefer = function() return false, "人物模组未启用" end
proxy.ensure = function(gs)
    if type(gs) == "table" then
        gs.successionState = gs.successionState or {}
        return gs.successionState
    end
    return {}
end
proxy.reconcile = function() end
proxy.process = function()
    return { succeeded = 0, regencies = 0, reconciled = 0 }
end

-- 未登记的字段返回 nil（调用方必须判空）。
return setmetatable(proxy, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
