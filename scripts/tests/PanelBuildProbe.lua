-- 验证世界生成面板能正常构建（不依赖渲染）
--   SHOT_MODE=1 <runtime> tests/PanelBuildProbe.lua -tool_mode -graphicsheadless -nosound
local UI = require("urhox-libs/UI")
local WorldGenPanel = require("ui.WorldGenPanel")

local function log(...) print("[PanelBuild]", ...) end

-- 造一个 root（真实 UI 树）
local okInit, errInit = pcall(function()
    UI.Init({ theme = "default-dark", scale = UI.Scale.DEFAULT })
end)
log("UI.Init = " .. tostring(okInit) .. (okInit and "" or ("  " .. tostring(errInit))))

local root = UI.Panel { width = 800, height = 600 }
UI.SetRoot(root)

local applied = nil
local ok, err = pcall(function()
    WorldGenPanel.show({
        root = root,
        mode = "terrain",
        onApply = function(p) applied = p end,
    })
end)
log("show() = " .. tostring(ok) .. (ok and "" or (" 错误=" .. tostring(err))))

-- 尺寸预设是否真的出现在面板里
local function countText(widget, acc)
    acc = acc or {}
    local props = widget.props
    if props and props.text then acc[#acc + 1] = tostring(props.text) end
    local children = widget.children or (widget.props and widget.props.children)
    if children then
        for _, c in ipairs(children) do countText(c, acc) end
    end
    return acc
end

local texts = countText(root)
local joined = table.concat(texts, "|")
log("文本数 = " .. #texts)
for _, key in ipairs({ "小", "标准", "横屏", "方块", "手机竖", "大世界", "自定义尺寸", "地图尺寸" }) do
    log(string.format("含「%s」= %s", key, tostring(joined:find(key, 1, true) ~= nil)))
end

log(ok and "PASS" or "FAIL")
