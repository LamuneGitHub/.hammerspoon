--[[
[프로그램 목적 및 핵심 기능 요약]
특정 macOS 앱에서 ESC 키를 눌렀을 때 앱별 동작(앱 종료 cmd+q, 창 닫기 cmd+w, 또는 toggleApplication 호출)을
실행하도록 해주는 Hammerspoon 유틸리티 모듈입니다.
앱별 ESC 동작 설정은 외부 INI 파일(esc_toggle_apps.ini)로 관리하며, 공통 INI 파서(lamune_ini.lua)를
사용하여 설정을 읽고 변경 사항을 안전하게 반영합니다.

---
# esc_toggle_manager.lua 상세 설명

## 1. 주요 동작 규칙
* `qView`에서 ESC 누름 → `cmd + q` (앱 종료)
* `Markdown Peek`에서 ESC 누름 → `cmd + w` (현재 창/문서 닫기)
* 그 외 INI에 등록된 앱에서 ESC 누름 → 기존 `toggleApplication(appName)` 호출
* 설정 파일: `~/.hammerspoon/esc_toggle_apps.ini` (없으면 기본 템플릿 자동 생성)

## 2. INI 설정 형식 예시 (`esc_toggle_apps.ini`)
```ini
[EscActions]
# 앱이름 = 동작 (quit / close / toggle)
qView = quit
Markdown Peek = close
# 기타 앱은 toggle 또는 생략 시 toggle 처리
```
---
]]

local IniUtil = require("lamune_ini")

local M = {}

local iniPath = hs.configdir .. "/esc_toggle_apps.ini"
local escIniOpts = {
    commentPrefixes = { "#" },
    inlineComments = true,
    skipEmptyValues = true,
}

-- 기본 앱 동작 테이블 (INI 파일이 없거나 파싱 실패 시 폴백으로 사용)
local defaultAppActions = {
    ["qView"] = "quit",
    ["Markdown Peek"] = "close",
}

local escToggleHotkey = nil
local appWatcher = nil

-- INI 파일이 없으면 기본 템플릿 생성
local function ensureDefaultIni(path)
    if hs.fs.attributes(path) then
        return true
    end

    local template = [[
[EscActions]
# ESC 키 동작 지정:
#   quit   -> cmd + q (앱 종료)
#   close  -> cmd + w (현재 창 닫기)
#   toggle -> toggleApplication(appName) 호출
qView = quit
Markdown Peek = close
]]

    local f = io.open(path, "w")
    if not f then
        return false
    end
    f:write(template)
    f:close()
    return true
end

-- INI 파일에서 [EscActions] 설정을 읽어 { [appName] = actionType } 테이블로 반환
local function loadEscAppActions(path)
    ensureDefaultIni(path)

    local iniData = IniUtil.parse(path, escIniOpts)
    if not iniData or not iniData.sections or not iniData.sections.EscActions then
        -- 파싱 실패 또는 섹션 누락 시 기본값 복사 반환
        local fallback = {}
        for appName, act in pairs(defaultAppActions) do
            fallback[appName] = act
        end
        return fallback
    end

    local appActions = {}
    for _, entry in ipairs(iniData.sections.EscActions) do
        local appName = IniUtil.trim(entry.key)
        local actionType = IniUtil.trim(entry.value):lower()

        if appName ~= "" then
            -- 별칭/동의어 정규화
            if actionType == "cmd+q" or actionType == "cmdq" then
                actionType = "quit"
            elseif actionType == "cmd+w" or actionType == "cmdw" then
                actionType = "close"
            elseif actionType == "" then
                actionType = "toggle"
            end
            appActions[appName] = actionType
        end
    end

    -- INI가 비어 있는 예외 상황에서도 qView, Markdown Peek 기본값 보장
    if next(appActions) == nil then
        for appName, act in pairs(defaultAppActions) do
            appActions[appName] = act
        end
    end

    return appActions
end

-- 선택된 앱 이름에 따라 ESC 동작 수행
local function runEscActionForApp(appName, actionType)
    if actionType == "quit" then
        hs.eventtap.keyStroke({ "cmd" }, "q", 0)
    elseif actionType == "close" then
        hs.eventtap.keyStroke({ "cmd" }, "w", 0)
    else
        if type(toggleApplication) == "function" then
            toggleApplication(appName)
        else
            print("[EscToggle] toggleApplication 함수를 찾을 수 없습니다: " .. tostring(appName))
        end
    end
end

-- 기존 핫키 및 앱 감시자 정리 (재초기화/리로드 시 중복 방지)
local function cleanupBindings()
    if escToggleHotkey then
        escToggleHotkey:disable()
        escToggleHotkey:delete()
        escToggleHotkey = nil
    end
    if appWatcher then
        appWatcher:stop()
        appWatcher = nil
    end
end

-- 기존 함수명 호환 유지: bindEscToToggleApp(appNamesOrMap)
-- - appNamesOrMap이 문자열 배열이면 해당 앱들을 "toggle"로 등록
-- - nil이면 INI 파일([EscActions])에서 앱 목록과 동작을 로드
function bindEscToToggleApp(appNamesOrMap)
    cleanupBindings()

    local appActions = loadEscAppActions(iniPath)

    -- 호출부에서 명시적으로 앱 목록을 넘긴 경우 반영
    if type(appNamesOrMap) == "table" and #appNamesOrMap > 0 then
        local overrideMap = {}
        for _, name in ipairs(appNamesOrMap) do
            -- INI에 이미 지정된 동작(quit/close 등)이 있으면 유지하고, 없으면 toggle 지정
            overrideMap[name] = appActions[name] or "toggle"
        end
        appActions = overrideMap
    end

    escToggleHotkey = hs.hotkey.new({}, "escape", function()
        local app = hs.application.frontmostApplication()
        if not app then
            return
        end
        local appName = app:name()
        local actionType = appActions[appName]
        if actionType then
            runEscActionForApp(appName, actionType)
        end
    end)

    -- hs.window.filter 대신 가벼운 hs.application.watcher 사용 (로딩 지연 개선)
    appWatcher = hs.application.watcher.new(function(appName, eventType, appObject)
        if eventType == hs.application.watcher.activated then
            if appActions[appName] then
                escToggleHotkey:enable()
            else
                escToggleHotkey:disable()
            end
        elseif eventType == hs.application.watcher.deactivated then
            if appActions[appName] then
                escToggleHotkey:disable()
            end
        end
    end)
    appWatcher:start()

    local currentApp = hs.application.frontmostApplication()
    if currentApp and appActions[currentApp:name()] then
        escToggleHotkey:enable()
    end

    return escToggleHotkey, appWatcher
end

-- INI 설정 파일을 기본 편집기로 여는 헬퍼
function M.openConfig()
    ensureDefaultIni(iniPath)
    hs.execute(string.format("open %q", iniPath))
end

-- INI 설정을 다시 읽고 바인딩 갱신
function M.reload()
    return bindEscToToggleApp(nil)
end

-- 전역 관리자 등록 (기존 _G.escToggleManager 구조 유지)
_G.escToggleManager = {
    bind = bindEscToToggleApp,
    reload = M.reload,
    openConfig = M.openConfig,
    hotkey = function() return escToggleHotkey end,
    watcher = function() return appWatcher end,
}

-- 기본 초기화 실행
bindEscToToggleApp(nil)

return M
