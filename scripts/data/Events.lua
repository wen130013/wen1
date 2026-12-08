-- ============================================================================
-- Events.lua — 事件定义的**公共注册表**（原数据层 · 2026-09-13）
--
-- 🔴 2026-12-03：**官方事件数据已搬进「历史事件」模组**（mods/100012/events.lua）。
--   本文件只剩注册/查询接口，本体不再内置任何事件数据：
--     · 模组加载时调 Events.add(...) 把自家事件逐条注册进来
--     · 关掉事件模组 → 这张表是空的 → 一条事件都不会抽到
--
-- 事件 = 「什么时候可能发生」+「发生了什么」+「玩家怎么选」+「选完有什么效果」。
--
-- 一条事件：
--   {
--     id     = "harvest_good",      -- 稳定 id（存档/调试用）
--     title  = "丰年",              -- 弹窗标题
--     text   = "……",                -- 正文
--     weight = 10,                  -- 权重（越大越容易抽到；0 = 不参与随机）
--     once   = true,                -- 是否只能发生一次（默认 false）
--     minYear / maxYear = -770,     -- 可选：只在这段时间内可能发生
--     cond   = function(gs, f) end, -- 可选：额外条件（返回 true 才可能发生）
--     choices = {                   -- 1~4 个选项
--       { text = "…", effects = { … } },
--     },
--   }
--
-- 效果（effects 里可以混着写，按顺序执行）：
--   { res = "gold", add = 120 }                      -- 加减资源（含注册型资源，见 Resources.lua）
--   { mod = { key="goldIncome", op="mul", value=0.1, months=12 } }
--                                                    -- 临时修正（走 Modifiers 管道，months 个月后自动撤销）
--   { msg = "……" }                                    -- 往消息栏写一条
--   { hook = "war_declared", payload = { … } }        -- 触发脚本钩子（事件也能被别人挂钩）
--
-- ⚠️ 效果只走"插座"（Resources / Modifiers / Hooks），事件自己不改游戏内部状态 ——
--    这样模组后加的资源/加成，事件一样能用。
--
-- 注册（**模组 / 扩展内容用** · 2026-09-15 补）：
--   local Events = require("data.Events")
--   Events.add{ id="100237_xxx", title="…", text="…", choices={ … } }
--   → **追加**式（只写自己那条，官方的自动留着）；id 撞车时整个替换
-- ============================================================================

local Events = {}

-- 说明：这里刻意**不用严格的 @class 标注** —— 事件的 effects 里是"开放结构"
--   （res/mod/msg/hook 各种键），写死类型会让 LSP 报 assign-type-mismatch，
--   而事件表本来就该是"随便加字段"的数据，字段含义见文件头注释。

---@type table[] 事件定义（由各事件模组通过 Events.add 注册；本体不再内置数据）
Events.defs = {}

--- 注册一条事件（**模组 / 扩展内容用** · 2026-09-15）
---
--- 为什么要有它：
---   原来模组想加事件，只能**整张表替换** `Events.defs` —— 那就得把官方这几条**抄一遍**，
---   官方一更新模组就过时；两个模组都加事件时，后加载的还会把前面的**整张挤掉**。
---   有了这个口，模组**只写自己那条**，官方的自动留着（和 `Policies.addCard` / `Cultures.add` 一样是**追加**式）。
---
--- 用法：
---   local Events = require("data.Events")
---   Events.add{
---     id = "100237_meng_zhi_meng",   -- ⚠️ 建议带自己的模组前缀，避免和官方/别的模组撞 id
---     title = "弭兵之盟", text = "……", weight = 8,
---     choices = { { text = "歃血为盟（名声 +10）", effects = { { res = "prestige", add = 10 } } } },
---   }
---
--- id 撞车时：**后来的整个替换掉前面的** —— 模组想改官方某条事件也是这么干
---@param def table { id, title, text, choices, weight?, once?, cond?, minYear?, maxYear? }
---@return boolean ok
---@return string|nil reason
function Events.add(def)
    if type(def) ~= "table" or not def.id then return false, "事件必须有 id" end
    if not def.title then return false, "事件必须有 title" end
    if type(def.choices) ~= "table" or #def.choices == 0 then
        return false, "事件至少要有一个选项（choices）"
    end
    if def.weight == nil then def.weight = 10 end       -- 不写权重就按 10（和其它条目一致）

    for i, e in ipairs(Events.defs) do
        if e.id == def.id then
            Events.defs[i] = def        -- 撞 id → 整个替换
            return true, nil
        end
    end
    Events.defs[#Events.defs + 1] = def
    return true, nil
end

--- 按 id 取事件定义
---@param id string
---@return table|nil
function Events.get(id)
    for _, e in ipairs(Events.defs) do
        if e.id == id then return e end
    end
    return nil
end

return Events
