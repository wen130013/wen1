-- ============================================================================
-- WandererService.lua — 转发层（2026-11-16 真拆分）
--
-- 实现已搬进 mods/100007/WandererService.lua（人物与官制模组）。
-- 模组目录被删掉时降级为空代理，游戏照常启动。
-- ============================================================================

local ok, mod = pcall(require, "100007.WandererService")
if ok and type(mod) == "table" then
    return mod
end

print("[WandererService] ⚠️ 模组 100007 缺失 → 空代理模式（侠客功能不可用）")
print("[WandererService]    原因：" .. tostring(mod))

local proxy = {}
proxy.isEnabled = function() return false end
return setmetatable(proxy, {
    __index = function(_, k)
        if type(k) == "string" then return function() return nil end end
        return nil
    end,
})
