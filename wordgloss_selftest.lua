--[[--
「联网翻译设置 → 测试配置」：拿当前选中的引擎真发两次请求。

为什么要分开测两条链路：

  ① 单词释义 translate_all()：wordgloss 的主业。模型必须回一个**按位置对齐的
     JSON 字符串数组**，插件靠下标把释义对回单词。这条链路坏了不会报错，只会
     导致满页释义串位或大面积空缺——所以测试必须校验"返回了几个、顺序对不对"，
     光看有没有 HTTP 200 说明不了任何问题。
  ② 整句翻译 translate_sentence()：划词翻译用，另一套 prompt、另一种解析（纯文本）。

两条链路互相独立，一个坏一个好是完全可能的，所以分开报、分开下结论。

拼报告（format_report）是纯函数，跑请求（run_gloss / run_sentence）单独一层，
离线测试可以直接喂假数据断言文案。
]]

local AI = require("wordgloss_ai")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local SelfTest = {}

-- 三个词刻意选了不同词性：名词 / 动词 / 形容词。模型翻错词性、漏词最容易在这儿露出来。
SelfTest.WORDS = { "apple", "wander", "stubborn" }
SelfTest.SENTENCE = "It is a truth universally acknowledged, that a single man in "
    .. "possession of a good fortune, must be in want of a wife."
SelfTest.WORD_LIMIT = 12
SelfTest.PREVIEW_CHARS = 300

-- 计时用墙钟。os.clock 是 CPU 时间，网络等待期间几乎不动，测出来永远是 0.0 秒。
local function now_seconds()
    local ok, socket = pcall(require, "socket")
    if ok and type(socket) == "table" and type(socket.gettime) == "function" then
        local ok_time, value = pcall(socket.gettime)
        if ok_time and type(value) == "number" then return value end
    end
    return os.time()
end
SelfTest.now = now_seconds

function SelfTest.seconds_text(value)
    if type(value) ~= "number" or value < 0 then return "?" end
    if value < 10 then return string.format("%.1f", value) end
    return string.format("%.0f", value)
end

-- 按字节预算截断，但退到 UTF-8 字符边界上收刀，避免把汉字劈成半个、
-- 报告里出现「◆◈」（ai_translator 曾经踩过这个坑）。
function SelfTest.shorten(text, limit)
    limit = limit or SelfTest.PREVIEW_CHARS
    text = tostring(text or ""):gsub("%s+", " ")
    local length = #text
    if length <= limit then return text end
    local cut = limit
    while cut > 0 do
        local byte = text:byte(cut + 1)
        -- 128..191 是 UTF-8 续字节：切点落在这里说明正劈在字符中间，往前退一格。
        if not byte or byte < 128 or byte > 191 then break end
        cut = cut - 1
    end
    return text:sub(1, cut) .. "…"
end

-- 引擎错误结构是 { message, code, kind } 或纯字符串，这里统一成一行人话。
function SelfTest.error_text(err)
    if err == nil then return _("未知错误") end
    if type(err) == "table" then
        local message = err.message or err.raw
        if message == nil or message == "" then return _("未知错误") end
        return tostring(message)
    end
    return tostring(err)
end

-- 常见错误给一句"下一步该改哪里"，比裸的 HTTP 码有用。
function SelfTest.error_hint(err)
    local message = SelfTest.error_text(err)
    local code = type(err) == "table" and tonumber(err.code) or nil
    if message:find("API密钥未填写", 1, true) then
        return _("到「联网翻译设置」里这个引擎的设置项填上 API密钥")
    end
    if message:find("Base URL 未填写", 1, true) then
        return _("到引擎设置里补 Base URL（一般以 /v1 结尾）")
    end
    if code == 401 or code == 403 then
        return _("密钥无效或没有权限，重新填一次密钥")
    end
    if code == 429 then
        return _("被限流了，等一会儿再测，或换更小的模型")
    end
    if code == 456 then
        return _("DeepL 本月额度用尽，换免费版密钥或换引擎")
    end
    if message:find("网络", 1, true) or message:find("超时", 1, true)
        or message:find("timeout", 1, true) then
        return _("网络不通或超时：国内网络可先切回免费的 Edge 试试")
    end
    if message:find("无法解析", 1, true) then
        return _("模型没按要求返回 JSON 数组——释义会串位，建议换模型或降低温度")
    end
    return nil
end

function SelfTest.key_state(key)
    if key == nil or key == "" then return _("未填写") end
    return _("已填写")
end

-- 报告头部的配置信息。和「设置」菜单里看到的字段一一对应，方便边看报告边改。
function SelfTest.engine_lines(ai, engine_id)
    local lines = {}
    local ok, cfg = pcall(function() return ai:config(engine_id) end)
    if not ok or type(cfg) ~= "table" then
        lines[#lines + 1] = T(_("配置：%1"), _("读取失败"))
        return lines
    end
    if cfg.kind == "edge" then
        lines[#lines + 1] = _("接口：Microsoft Edge 公共翻译接口（免费，无需密钥）")
    elseif cfg.kind == "google" then
        lines[#lines + 1] = _("接口：Google 翻译公共接口（免费，无需密钥）")
    elseif cfg.kind == "deepl" then
        lines[#lines + 1] = T(_("接口：%1（%2版）"), AI.deepl_server(cfg.api_type),
            cfg.api_type == "pro" and _("专业") or _("免费"))
        lines[#lines + 1] = T(_("API密钥：%1"), SelfTest.key_state(cfg.api_key))
    else
        lines[#lines + 1] = T(_("接口：%1"), AI.chat_url(cfg.base_url) or _("Base URL 未填写"))
        lines[#lines + 1] = T(_("模型：%1"),
            (cfg.model ~= nil and cfg.model ~= "") and tostring(cfg.model) or _("未填写"))
        lines[#lines + 1] = T(_("API密钥：%1"), SelfTest.key_state(cfg.api_key))
    end
    return lines
end

-- 对齐检查：返回 (译出来的个数, 缺的词列表)。空串和纯空白都算没译出来。
function SelfTest.alignment(words, results)
    local filled, missing = 0, {}
    for index = 1, #words do
        local value = type(results) == "table" and results[index] or nil
        if type(value) == "string" and value:match("%S") then
            filled = filled + 1
        else
            missing[#missing + 1] = words[index]
        end
    end
    return filled, missing
end

--[[--
跑一次单词释义。

返回 { ok, filled, missing, words, results, elapsed, err }。
ok 只有在"每个词都拿到了释义"时才为真——少一个都算失败，因为那正是用户会看到的空洞。
]]
function SelfTest.run_gloss(ai, engine_id, target, words, limit)
    words = words or SelfTest.WORDS
    local started = SelfTest.now()
    local called, results, err = pcall(function()
        return ai:translate_all(words, {
            engine = engine_id,
            source_lang = "auto",
            target_lang = target,
            max_gloss_chars = limit or SelfTest.WORD_LIMIT,
        })
    end)
    local elapsed = SelfTest.now() - started
    local run = { words = words, elapsed = elapsed }
    if not called then
        run.ok = false
        run.err = results
        return run
    end
    local filled, missing = SelfTest.alignment(words, results)
    run.results = results
    run.filled = filled
    run.missing = missing
    run.ok = filled == #words
    run.err = run.ok and nil or err
    return run
end

function SelfTest.run_sentence(ai, engine_id, target, text)
    text = text or SelfTest.SENTENCE
    local started = SelfTest.now()
    local called, value, err = pcall(function()
        return ai:translate_sentence(text, {
            engine = engine_id,
            source_lang = "auto",
            target_lang = target,
        })
    end)
    local elapsed = SelfTest.now() - started
    local run = { text = text, elapsed = elapsed }
    if not called then
        run.ok = false
        run.err = value
        return run
    end
    if type(value) ~= "string" or not value:match("%S") then
        run.ok = false
        run.err = err or _("返回了空译文")
        return run
    end
    run.ok = true
    run.output = value
    return run
end

--[[--
拼报告（纯函数，不联网）。ctx 字段：

  engine_name, info = { "接口：…", "模型：…" }, target
  gloss    = run_gloss 的返回
  sentence = run_sentence 的返回
]]
function SelfTest.format_report(ctx)
    ctx = ctx or {}
    local lines = {}
    lines[#lines + 1] = T(_("配置测试 · %1"), ctx.engine_name or _("未知引擎"))
    for _, line in ipairs(ctx.info or {}) do
        lines[#lines + 1] = line
    end
    lines[#lines + 1] = T(_("目标语言：%1（单词释义固定简体中文，由 prompt 决定）"),
        tostring(ctx.target or "ZH"))
    lines[#lines + 1] = ""

    local gloss = ctx.gloss or {}
    local words = gloss.words or SelfTest.WORDS
    lines[#lines + 1] = T(_("【单词释义】%1 个词：%2"), tostring(#words),
        table.concat(words, " / "))
    if gloss.ok then
        lines[#lines + 1] = T(_("结果：✅ 成功（%1 秒）"), SelfTest.seconds_text(gloss.elapsed))
        for index = 1, #words do
            local value = gloss.results and gloss.results[index]
            lines[#lines + 1] = T(_("  %1 → %2"), words[index], tostring(value or "—"))
        end
        lines[#lines + 1] = T(_("对齐：%1/%2，顺序一致 ✓"), tostring(gloss.filled or #words),
            tostring(#words))
    else
        lines[#lines + 1] = T(_("结果：❌ 失败（%1 秒）"), SelfTest.seconds_text(gloss.elapsed))
        if type(gloss.results) == "table" then
            for index = 1, #words do
                local value = gloss.results[index]
                if type(value) == "string" and value:match("%S") then
                    lines[#lines + 1] = T(_("  %1 → %2"), words[index], value)
                end
            end
            lines[#lines + 1] = T(_("对齐：%1/%2，缺：%3"), tostring(gloss.filled or 0),
                tostring(#words),
                (#(gloss.missing or {}) > 0) and table.concat(gloss.missing, " / ") or _("无"))
        end
        lines[#lines + 1] = T(_("错误：%1"), SelfTest.error_text(gloss.err))
        local hint = SelfTest.error_hint(gloss.err)
        if hint then lines[#lines + 1] = T(_("   → %1"), hint) end
    end

    lines[#lines + 1] = ""
    local sentence = ctx.sentence or {}
    lines[#lines + 1] = T(_("【整句翻译】%1 字符"), tostring(#(sentence.text or "")))
    if sentence.ok then
        lines[#lines + 1] = T(_("结果：✅ 成功（%1 秒）"), SelfTest.seconds_text(sentence.elapsed))
        lines[#lines + 1] = T(_("译文：%1"), SelfTest.shorten(sentence.output))
    else
        lines[#lines + 1] = T(_("结果：❌ 失败（%1 秒）"), SelfTest.seconds_text(sentence.elapsed))
        lines[#lines + 1] = T(_("错误：%1"), SelfTest.error_text(sentence.err))
        local hint = SelfTest.error_hint(sentence.err)
        if hint then lines[#lines + 1] = T(_("   → %1"), hint) end
    end

    lines[#lines + 1] = ""
    if gloss.ok and sentence.ok then
        lines[#lines + 1] = _("结论：✅ 单词释义与整句翻译都正常，这个引擎可以放心用。")
    elseif gloss.ok then
        lines[#lines + 1] = _("结论：⚠️ 单词释义正常，整句翻译失败——划词翻译用不了，屏幕注释不受影响。")
    elseif sentence.ok then
        lines[#lines + 1] = _("结论：⚠️ 整句翻译正常，单词释义失败——屏幕上的生词注释会大面积缺失。")
    else
        lines[#lines + 1] = _("结论：❌ 两条链路都失败。先按上面的提示改配置；急着用可切回免费的 Edge。")
    end
    return table.concat(lines, "\n")
end

--[[--
划词翻译用的目标语言。与 wordgloss_live.lua 的 getTargetLanguage 同一套规则：
先看用户给 Edge 选的语言，没有再取 KOReader 界面语言，转成 2 字母大写（ZH / EN …）。

不直接 require wordgloss_live 是故意的：那个模块一加载就带一堆 monkey-patch 的副作用，
为了读一个设置不值得。
]]
function SelfTest.sentence_lang()
    local store = rawget(_G, "G_reader_settings")
    local lang
    if store and store.readSetting then
        lang = store:readSetting("edge_to_language")
        if not lang then
            local ui_lang = store:readSetting("language")
            if ui_lang and ui_lang ~= "" then
                local base = ui_lang:match("(.*)[-_]") or ui_lang
                if base == "C" then
                    lang = "ZH"
                else
                    lang = base:upper()
                end
            end
        end
    end
    if lang == nil or lang == "" then return "ZH" end
    return lang
end

-- 真跑一遍：当前引擎 + 单词释义 + 整句翻译。deps 只为离线测试注入假对象。
function SelfTest.build_report(plugin, deps)
    deps = deps or {}
    local ai = deps.ai or AI:new{}
    local engine_id = deps.engine or ai:engine()
    local engine = AI.by_id(engine_id) or AI.by_id(AI.DEFAULT_ENGINE)
    local target = deps.target or SelfTest.sentence_lang()
    local limit = SelfTest.WORD_LIMIT
    if plugin and plugin.getSetting then
        limit = tonumber(plugin:getSetting("max_gloss_chars", SelfTest.WORD_LIMIT))
            or SelfTest.WORD_LIMIT
    end

    logger.info("wordgloss: 开始测试配置，引擎 = " .. tostring(engine.id))
    local report = SelfTest.format_report{
        engine_name = engine.name,
        info = SelfTest.engine_lines(ai, engine.id),
        target = target,
        gloss = SelfTest.run_gloss(ai, engine.id, target, deps.words, limit),
        sentence = SelfTest.run_sentence(ai, engine.id, target, deps.sentence),
    }
    logger.info("wordgloss: 测试配置结束，引擎 = " .. tostring(engine.id))
    return report
end

return SelfTest
