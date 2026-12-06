--[[
[프로그램 목적 및 핵심 기능 요약]
Finder, qView 등 macOS 앱에서 선택·열람 중인 파일을 단축키와 오버레이 화면으로
빠르게 이동·복사·삭제·실행 취소(Undo)할 수 있는 Hammerspoon 파일 관리 모듈입니다.
외부 설정 파일(quick_filer.ini) 읽기 및 설정 저장을 공통 INI 유틸리티(lamune_ini.lua)로 통합했습니다.
]]

local IniUtil = require("lamune_ini")

local M = {}

-- =========================================================================
-- 디버그 로그 설정 (필요 시 true로 변경하여 콘솔 확인)
-- =========================================================================
local DEBUG = false
local function dlog(fmt, ...)
    if DEBUG then
        hs.printf("[QF Debug] " .. fmt, ...)
    end
end

-- =========================================================================
-- 전역 상태 및 설정 변수
-- =========================================================================
local iniPath = os.getenv("HOME") .. "/.hammerspoon/quick_filer.ini"
local quickFilerIniOpts = {
    commentPrefixes = { "//" },
    inlineComments = false, -- 경로에 '#' 등이 포함될 수 있으므로 '//' 줄 주석만 무시
    skipEmptyValues = true,
}

local destinations = {}       -- 단축키(문자) -> 목적지 경로 매핑 테이블
local destOrder = {}          -- 오버레이에 표시할 목적지 순서 유지용 배열
local showNotification = true -- 작업 완료 후 알림 표시 여부
local useParentBaseDir = false
local useRootBaseDir = false
local rootBaseDir = ""
local undoStack = {}          -- 실행 취소(Undo) 이력 스택
local lastSelectedDir = nil   -- 마지막으로 선택/처리되었던 파일의 부모 폴더 경로 저장

local isFileManageMode = false -- 파일 관리 모드 활성화 여부 플래그
local overlayCanvas = nil      -- 목적 폴더 선택 화면(오버레이) 캔버스 객체
local overlayKeyTap = nil      -- 오버레이 전용 키 이벤트 가로채기 객체
local globalHotkeyTap = nil    -- 전역 키 이벤트 가로채기 객체

-- =========================================================================
-- 0. 활성 앱 경로 추출, 키 변환 및 셸 이스케이프 공통 헬퍼 함수
-- =========================================================================

-- 셸 명령어 인자 안전 이스케이프 ('$' 변수 확장 및 특수문자 해석 완전 차단)
local function shellEscape(str)
    return "'" .. tostring(str):gsub("'", "'\\''") .. "'"
end

-- 물리 keyCode를 소문자 단일 문자로 변환하는 헬퍼 (한/영 입력기 무관 키 매칭용)
local function getBaseCharFromKeyCode(keyCode)
    local keyStr = hs.keycodes.map[keyCode]
    if keyStr and #keyStr == 1 then
        return keyStr:lower()
    end
    return nil
end

-- URL 인코딩된 문자열(%20 등)을 일반 UTF-8 문자열로 디코딩
function decodeURI(str)
    return (str:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- Finder에서 선택된 항목(파일/폴더)들의 POSIX 경로를 반환
function getFinderPath()
    local script = [[
        tell application "Finder"
            set sel to selection
            if (count of sel) > 0 then
                set paths to {}
                repeat with f in sel
                    set end of paths to POSIX path of (f as alias)
                end repeat
                set AppleScript's text item delimiters to linefeed
                return paths as text
            else
                try
                    return POSIX path of (target of front window as alias)
                on error
                    return POSIX path of (path to desktop)
                end try
            end if
        end tell
    ]]
    local ok, result = hs.osascript.applescript(script)
    if ok and result and result ~= "" then
        return result
    end
    return nil
end

-- macOS 접근성 API(AXDocument)를 통해 지정된 앱의 포커스된 창에 연결된 파일/문서 경로 추출
function getAXDocumentPath(app)
    local axApp = hs.axuielement.applicationElement(app)
    if not axApp then return nil end
    local axWin = axApp:attributeValue("AXFocusedWindow")
    if not axWin then return nil end
    local doc = axWin:attributeValue("AXDocument")
    if doc and type(doc) == "string" and doc ~= "" then
        local path = doc:gsub("^file://localhost", ""):gsub("^file://", "")
        return decodeURI(path)
    end
    return nil
end

-- 현재 최상단 활성 앱(Finder 또는 일반 문서/이미지 뷰어)의 대상 경로를 통합 반환
function getActiveAppDocumentPath()
    local app = hs.application.frontmostApplication()
    if not app then return nil end
    local path = (app:bundleID() == "com.apple.finder")
        and getFinderPath()
        or getAXDocumentPath(app)
    if path then
        return path:gsub("%s+$", "")
    end
    return nil
end

-- =========================================================================
-- 1. INI 설정 파일 열기, 로드 및 옵션 저장
-- =========================================================================

function M.openConfig()
    if not hs.fs.attributes(iniPath) then
        local defaultIni = [[
[Destinations]
// 형식: 할당키 = 경로 (절대경로 및 상대경로 모두 지원)
1 = ~/Downloads/Sorted/Images
2 = ~/Downloads/Sorted/Documents
q = ./selected
w = ./backup

[Settings]
// 실행 후 우측 상단 알림 표시 여부 (true / false)
show_notification = true
useParentBaseDir = false
useRootBaseDir = false
rootBaseDir = ~/Downloads
]]
        local f = io.open(iniPath, "w")
        if f then
            f:write(defaultIni)
            f:close()
        end
    end
    hs.execute("open " .. shellEscape(iniPath))
end

function M.loadConfig()
    destinations = {}
    destOrder = {}

    showNotification = true
    useParentBaseDir = false
    useRootBaseDir = false
    rootBaseDir = ""

    local iniData = IniUtil.parse(iniPath, quickFilerIniOpts)
    if not iniData then
        dlog("loadConfig 실패: iniData가 nil입니다. (%s)", iniPath)
        hs.alert.show("quick_filer.ini 파일을 찾을 수 없습니다. 생성 후 엽니다.")
        M.openConfig()
        return false
    end

    -- [Destinations] 섹션 로드
    local destList = iniData.sections.Destinations or {}
    for _, entry in ipairs(destList) do
        local k = entry.key:lower()
        destinations[k] = entry.value
        table.insert(destOrder, { key = k, path = entry.value })
    end

    -- [Settings] 섹션 로드
    local settingsMap = iniData.map.Settings or {}
    if settingsMap["show_notification"] ~= nil then
        showNotification = (settingsMap["show_notification"]:lower() == "true")
    end
    if settingsMap["useparentbasedir"] ~= nil then
        useParentBaseDir = (settingsMap["useparentbasedir"]:lower() == "true")
    end
    if settingsMap["userootbasedir"] ~= nil then
        useRootBaseDir = (settingsMap["userootbasedir"]:lower() == "true")
    end
    if settingsMap["rootbasedir"] ~= nil then
        rootBaseDir = settingsMap["rootbasedir"]
    end

    return true
end

local function updateIniSetting(keyName, newValue)
    return IniUtil.updateKey(iniPath, "Settings", keyName, newValue, quickFilerIniOpts)
end

local function toggleUseRootBaseDir()
    local newValue = not useRootBaseDir
    useRootBaseDir = newValue
    updateIniSetting("useRootBaseDir", newValue)

    local statusMsg = newValue
        and ("ON (" .. (rootBaseDir ~= "" and rootBaseDir or "경로 미지정") .. ")")
        or "OFF"
    hs.alert.show("useRootBaseDir: " .. statusMsg, 1.0)
end

local function toggleUseParentBaseDir()
    local newValue = not useParentBaseDir
    useParentBaseDir = newValue
    updateIniSetting("useParentBaseDir", newValue)

    hs.alert.show("useParentBaseDir: " .. (newValue and "ON (부모 폴더 기준)" or "OFF (현재 폴더 기준)"), 1.0)
end

local function setRootBaseDirFromCurrentSelection()
    local rawPaths = getActiveAppDocumentPath()
    if not rawPaths or rawPaths == "" then
        hs.alert.show("현재 선택된 파일이나 폴더 경로를 가져올 수 없습니다.", 1.2)
        return false
    end

    local firstPath = rawPaths:match("^([^\r\n]+)")
    if not firstPath then return false end
    firstPath = firstPath:gsub("/+$", "")
    if firstPath == "" then firstPath = "/" end

    local attrMode = hs.fs.attributes(firstPath, "mode")
    local targetDir = nil

    if attrMode == "directory" then
        targetDir = firstPath
    elseif attrMode == "file" then
        targetDir = firstPath:match("^(.*)/[^/]+$") or "/"
    else
        hs.alert.show("유효한 파일 또는 폴더 경로가 아닙니다.", 1.2)
        return false
    end

    local homeDir = os.getenv("HOME")
    local displayOrSaveDir = targetDir
    if homeDir and targetDir:sub(1, #homeDir) == homeDir then
        local suffix = targetDir:sub(#homeDir + 1)
        displayOrSaveDir = (suffix == "" and "~") or ("~" .. suffix)
    end

    rootBaseDir = displayOrSaveDir
    useRootBaseDir = true
    updateIniSetting("rootBaseDir", rootBaseDir)
    updateIniSetting("useRootBaseDir", true)

    hs.alert.show("rootBaseDir 변경됨:\n" .. rootBaseDir, 1.2)
    return true
end

-- =========================================================================
-- 2. 경로 계산 및 현재 선택된 파일 추출
-- =========================================================================

local function resolvePath(rawPath, baseDir)
    local path = rawPath:gsub("^~", os.getenv("HOME"))
    if not path:match("^/") then
        path = baseDir .. "/" .. path
    end
    path = path:gsub("/%./", "/"):gsub("//+", "/")
    return path
end

local function getEffectiveBaseDir(currentFileDir)
    if useRootBaseDir and rootBaseDir ~= "" then
        local resolvedRoot = rootBaseDir:gsub("^~", os.getenv("HOME")):gsub("/+$", "")
        return resolvedRoot ~= "" and resolvedRoot or "/"
    elseif useParentBaseDir then
        local parentOfCurrent = currentFileDir:match("^(.*)/[^/]+$")
        if parentOfCurrent and parentOfCurrent ~= "" then
            return parentOfCurrent
        elseif currentFileDir:match("^/[^/]+$") then
            return "/"
        end
    end
    return currentFileDir
end

local function getSelectedFiles()
    local frontApp = hs.application.frontmostApplication()
    local files = {}
    if not frontApp then return files end

    local bundleID = frontApp:bundleID() or ""

    -- [1] Finder
    if bundleID == "com.apple.finder" then
        local script = [[
            tell application "Finder"
                set sel to selection
                set pathList to {}
                repeat with itemRef in sel
                    set end of pathList to POSIX path of (itemRef as alias)
                end repeat
                return pathList
            end tell
        ]]
        local ok, result = hs.osascript.applescript(script)
        if ok and type(result) == "table" then
            for _, p in ipairs(result) do
                table.insert(files, (p:gsub("/$", "")))
            end
        end
        if #files > 0 then
            lastSelectedDir = files[1]:match("^(.*)/[^/]+$") or lastSelectedDir
        end
        return files
    end

    -- [2] qView 및 문서/이미지 뷰어
    local win = frontApp:focusedWindow()
    if win then
        local docPath = getAXDocumentPath(frontApp)
        if docPath and hs.fs.attributes(docPath) then
            table.insert(files, docPath)
            lastSelectedDir = docPath:match("^(.*)/[^/]+$") or lastSelectedDir
            return files
        end

        local title = win:title() or ""
        local possiblePath = title:match("(/[^%-%(%)%[%]]+%.%w+)")
        if possiblePath then
            possiblePath = possiblePath:match("^%s*(.-)%s*$")
            if hs.fs.attributes(possiblePath) then
                table.insert(files, possiblePath)
                lastSelectedDir = possiblePath:match("^(.*)/[^/]+$") or lastSelectedDir
                return files
            end
        end
    end

    -- [3] 범용 앱: Cmd+C 클립보드 우회 추출
    local prevContents = hs.pasteboard.readAllData()
    hs.pasteboard.clearContents()
    hs.eventtap.keyStroke({"cmd"}, "c", 0)
    hs.timer.usleep(100000)

    local urls = hs.pasteboard.readURL()
    if urls then
        if type(urls) == "table" then
            for _, u in ipairs(urls) do
                if u.filePath then table.insert(files, u.filePath) end
            end
        elseif type(urls) == "string" and urls:match("^file://") then
            local decoded = hs.http.urlParts(urls).path
            if decoded then table.insert(files, decoded) end
        end
    end
    hs.pasteboard.writeAllData(prevContents)

    if #files > 0 then
        lastSelectedDir = files[1]:match("^(.*)/[^/]+$") or lastSelectedDir
    end

    return files
end

local function getUniqueTargetPath(dir, filename)
    local target = dir .. "/" .. filename
    if not hs.fs.attributes(target) then return target end
    local name, ext = filename:match("^(.*)%.([^%.]+)$")
    if not name then name = filename; ext = "" else ext = "." .. ext end
    local counter = 1
    while true do
        local candidate = string.format("%s/%s_%d%s", dir, name, counter, ext)
        if not hs.fs.attributes(candidate) then return candidate end
        counter = counter + 1
    end
end

-- =========================================================================
-- 3. 파일 작업 수행 (이동 / 복사 / 삭제) 및 실행 취소 (Undo)
-- =========================================================================

local function executeFileAction(mode, files, rawDestPath)
    local historyRecord = { mode = mode, items = {} }
    local successCount = 0

    for _, src in ipairs(files) do
        local currentFileDir = src:match("^(.*)/[^/]+$") or "."
        local filename = src:match("([^/]+)$")
        lastSelectedDir = currentFileDir

        if mode == "delete" then
            local trashDir = os.getenv("HOME") .. "/.Trash"
            local dst = getUniqueTargetPath(trashDir, filename)
            local ok = os.rename(src, dst)
            if not ok then
                os.execute(string.format("mv %s %s", shellEscape(src), shellEscape(dst)))
            end
            if hs.fs.attributes(dst) then
                table.insert(historyRecord.items, { src = src, dst = dst })
                successCount = successCount + 1
            else
                dlog("삭제 실패: src=%s -> dst=%s", src, dst)
            end
        else
            local baseDir = getEffectiveBaseDir(currentFileDir)
            local targetDir = resolvePath(rawDestPath, baseDir)
            os.execute("mkdir -p " .. shellEscape(targetDir))
            local dst = getUniqueTargetPath(targetDir, filename)

            if mode == "move" then
                local ok = os.rename(src, dst)
                if not ok then
                    os.execute(string.format("mv %s %s", shellEscape(src), shellEscape(dst)))
                end
                if hs.fs.attributes(dst) then
                    table.insert(historyRecord.items, { src = src, dst = dst })
                    successCount = successCount + 1
                else
                    dlog("이동 실패: src=%s -> dst=%s", src, dst)
                end
            elseif mode == "copy" then
                os.execute(string.format("cp -R %s %s", shellEscape(src), shellEscape(dst)))
                if hs.fs.attributes(dst) then
                    table.insert(historyRecord.items, { src = src, dst = dst })
                    successCount = successCount + 1
                else
                    dlog("복사 실패: src=%s -> dst=%s", src, dst)
                end
            end
        end
    end

    if successCount > 0 then
        table.insert(undoStack, historyRecord)
        if showNotification then
            local label = (mode == "move" and "이동 완료") or (mode == "copy" and "복사 완료") or "휴지통 이동"
            hs.alert.show(string.format("%s (%d개)", label, successCount), 0.8)
        end

        if mode == "move" or mode == "delete" then
            hs.timer.doAfter(0.05, function()
                hs.eventtap.keyStroke({}, "right", 0)
            end)
        end
    end
end

function M.undoLastAction()
    if #undoStack == 0 then
        hs.alert.show("취소할 이전 작업이 없습니다.", 1.2)
        return
    end

    local last = table.remove(undoStack)
    local restored = 0

    for _, item in ipairs(last.items) do
        lastSelectedDir = item.src:match("^(.*)/[^/]+$") or lastSelectedDir
        if last.mode == "move" or last.mode == "delete" then
            if hs.fs.attributes(item.dst) then
                local ok = os.rename(item.dst, item.src)
                if not ok then
                    os.execute(string.format("mv %s %s", shellEscape(item.dst), shellEscape(item.src)))
                end
                if hs.fs.attributes(item.src) then restored = restored + 1 end
            end
        elseif last.mode == "copy" then
            if hs.fs.attributes(item.dst) then
                os.execute("rm -rf " .. shellEscape(item.dst))
                restored = restored + 1
            end
        end
    end

    local actionName = (last.mode == "move" and "이동") or (last.mode == "copy" and "복사") or "삭제"
    hs.alert.show(string.format("실행 취소: %s 복구 완료 (%d개)", actionName, restored), 1.5)

    hs.timer.doAfter(0.1, function()
        hs.eventtap.keyStroke({}, "left", 0)
    end)
end

-- =========================================================================
-- 4. 목적 폴더 선택 화면 (오버레이) 표시 및 닫기
-- =========================================================================

local function closeOverlay()
    if overlayKeyTap then
        overlayKeyTap:stop()
        overlayKeyTap = nil
    end
    if overlayCanvas then
        overlayCanvas:delete()
        overlayCanvas = nil
    end
    if globalHotkeyTap and not globalHotkeyTap:isEnabled() then
        globalHotkeyTap:start()
    end
end

local function showDestinationOverlay(mode, files)
    closeOverlay()
    if not M.loadConfig() then return end

    local screen = hs.screen.mainScreen():frame()
    local rowHeight = 30
    local headerHeight = 92
    local footerHeight = 35
    local width = 680
    local height = headerHeight + (#destOrder * rowHeight) + footerHeight

    overlayCanvas = hs.canvas.new({
        x = screen.x + (screen.w - width) / 2,
        y = screen.y + (screen.h - height) / 2,
        w = width,
        h = height
    })

    overlayCanvas[1] = {
        type = "rectangle",
        action = "fill",
        fillColor = { red = 0.12, green = 0.13, blue = 0.15, alpha = 0.94 },
        roundedRectRadii = { xRadius = 12, yRadius = 12 }
    }

    local strokeColor = { red = 0.9, green = 0.7, blue = 0.2, alpha = 0.85 }
    local titleText = "목적 폴더 선택 화면 (조회 모드 — 선택된 파일 없음)"
    if mode == "move" then
        strokeColor = { red = 0.3, green = 0.7, blue = 1.0, alpha = 0.85 }
        titleText = string.format("목적 폴더 선택 — 이동(MOVE) (%d개 선택됨)", #files)
    elseif mode == "copy" then
        strokeColor = { red = 0.3, green = 0.9, blue = 0.5, alpha = 0.85 }
        titleText = string.format("목적 폴더 선택 — 복사(COPY) (%d개 선택됨)", #files)
    end

    overlayCanvas[2] = {
        type = "rectangle",
        action = "stroke",
        strokeColor = strokeColor,
        strokeWidth = 2,
        roundedRectRadii = { xRadius = 12, yRadius = 12 }
    }

    overlayCanvas[3] = {
        type = "text",
        text = titleText,
        textSize = 15,
        textColor = { white = 1.0, alpha = 1.0 },
        frame = { x = 20, y = 14, w = width - 40, h = 24 }
    }

    local rootDirStatusText = useRootBaseDir
        and string.format("[F10] 루트 폴더 사용 (ON: %s)  |  [F9] 현재 위치로 지정", rootBaseDir ~= "" and rootBaseDir or "미지정")
        or string.format("[F10] 루트 폴더 사용 (OFF: %s)  |  [F9] 현재 위치로 지정", rootBaseDir ~= "" and rootBaseDir or "미지정")
    local rootDirStatusColor = useRootBaseDir
        and { red = 0.4, green = 0.85, blue = 1.0, alpha = 1.0 }
        or { white = 0.65, alpha = 0.85 }

    overlayCanvas[4] = {
        type = "text",
        text = rootDirStatusText,
        textSize = 12,
        textFont = "Menlo",
        textColor = rootDirStatusColor,
        frame = { x = 20, y = 40, w = width - 40, h = 18 }
    }

    local parentDirStatusText = useParentBaseDir
        and "[F11] 부모 폴더 사용 (useParentBaseDir = ON)"
        or "[F11] 부모 폴더 사용 (useParentBaseDir = OFF)"
    local parentDirStatusColor = useParentBaseDir
        and { red = 0.4, green = 0.9, blue = 0.55, alpha = 1.0 }
        or { white = 0.65, alpha = 0.85 }

    overlayCanvas[5] = {
        type = "text",
        text = parentDirStatusText,
        textSize = 12,
        textFont = "Menlo",
        textColor = parentDirStatusColor,
        frame = { x = 20, y = 60, w = width - 40, h = 18 }
    }

    local idx = 6
    for i, item in ipairs(destOrder) do
        local yPos = headerHeight + (i - 1) * rowHeight
        overlayCanvas[idx] = {
            type = "text",
            text = string.format("[%s]", item.key:upper()),
            textSize = 14,
            textFont = "Menlo-Bold",
            textColor = { red = 1.0, green = 0.8, blue = 0.2, alpha = 1.0 },
            frame = { x = 25, y = yPos, w = 50, h = 24 }
        }
        idx = idx + 1
        overlayCanvas[idx] = {
            type = "text",
            text = item.path,
            textSize = 14,
            textFont = "Menlo",
            textColor = { white = 0.9, alpha = 0.95 },
            frame = { x = 80, y = yPos, w = width - 100, h = 24 }
        }
        idx = idx + 1
    end

    overlayCanvas[idx] = {
        type = "text",
        text = "ESC/Enter/F12: 닫기 | [F9]: 루트경로 지정 | [F10]: 루트토글 | [F11]: 부모토글 | [m]: INI 편집",
        textSize = 11,
        textColor = { white = 0.65, alpha = 0.9 },
        frame = { x = 20, y = height - 26, w = width - 40, h = 20 }
    }

    overlayCanvas:behavior({"canJoinAllSpaces", "fullScreenAuxiliary"})
    overlayCanvas:level(hs.canvas.windowLevels.screenSaver)
    overlayCanvas:show()

    -- 기존 globalHotkeyTap이 이벤트를 간섭하지 않도록 일시 정지
    if globalHotkeyTap and globalHotkeyTap:isEnabled() then
        globalHotkeyTap:stop()
    end

    overlayKeyTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(event)
        local flags = event:getFlags()
        local keyCode = event:getKeyCode()
        local char = (event:getCharacters(true) or ""):lower()
        local baseChar = getBaseCharFromKeyCode(keyCode) or char

        -- [닫기] ESC 키
        if keyCode == hs.keycodes.map["escape"] then
            closeOverlay()
            return true
        -- [닫기] Enter 키
        elseif keyCode == hs.keycodes.map["return"] or keyCode == hs.keycodes.map["padenter"] then
            closeOverlay()
            return true
        -- [닫기] F12 키
        elseif keyCode == hs.keycodes.map["f12"] then
            closeOverlay()
            return true
        -- [닫기] Cmd + Ctrl + /
        elseif flags.cmd and flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["/"] then
            closeOverlay()
            return true
        -- [루트 경로 지정] F9 키
        elseif not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["f9"] then
            hs.timer.doAfter(0, function()
                if setRootBaseDirFromCurrentSelection() then
                    showDestinationOverlay(mode, files)
                end
            end)
            return true
        -- [옵션 토글] F10 키
        elseif not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["f10"] then
            toggleUseRootBaseDir()
            showDestinationOverlay(mode, files)
            return true
        -- [옵션 토글] F11 키
        elseif not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["f11"] then
            toggleUseParentBaseDir()
            showDestinationOverlay(mode, files)
            return true
        -- [설정 편집] 단독 m 키
        elseif not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["m"] then
            closeOverlay()
            M.openConfig()
            return true
        -- [파일 작업 실행] 이동/복사 모드에서 등록된 목적지 단축키 입력 시 실행 (한/영 무관 baseChar 기준 매칭)
        elseif mode ~= "view" and not flags.cmd and not flags.ctrl and not flags.alt and baseChar and destinations[baseChar] then
            local targetRaw = destinations[baseChar]
            closeOverlay()
            executeFileAction(mode, files, targetRaw)
            return true
        end

        return true
    end)
    overlayKeyTap:start()
end

-- =========================================================================
-- 5. 트리거 및 유틸리티 함수
-- =========================================================================

function M.trigger(mode, rawDestPath)
    hs.timer.doAfter(0, function()
        M.loadConfig()
        local files = getSelectedFiles()

        if #files == 0 then
            if not rawDestPath and mode == "move" then
                showDestinationOverlay("view", {})
            else
                hs.alert.show("선택된 파일이 없습니다.", 1.0)
            end
            return
        end

        if mode == "delete" then
            executeFileAction("delete", files, nil)
        elseif rawDestPath then
            executeFileAction(mode, files, rawDestPath)
        else
            showDestinationOverlay(mode, files)
        end
    end)
end

local function enterFileManageMode()
    isFileManageMode = true
    if curStates then curStates.fileManageMode = true end
    closeOverlay()
    M.loadConfig()
end

local function exitFileManageMode()
    isFileManageMode = false
    if curStates then curStates.fileManageMode = false end
    closeOverlay()
end

function M.toggleMode()
    if ModeManager then
        ModeManager.toggle("filer")
    else
        if isFileManageMode then
            exitFileManageMode()
            disable_menubar_show()
        else
            enterFileManageMode()
            enable_menubar_show(BROWN)
        end
    end
end

function M.revealInFinder()
    hs.timer.doAfter(0, function()
        local files = getSelectedFiles()
        if #files == 0 then
            hs.alert.show("선택된 파일이 없습니다.", 1.0)
            return
        end

        if #files == 1 then
            os.execute("open -R " .. shellEscape(files[1]))
            return
        end

        local posixItems = {}
        for _, path in ipairs(files) do
            local escaped = path:gsub('\\', '\\\\'):gsub('"', '\\"')
            table.insert(posixItems, string.format('(POSIX file "%s")', escaped))
        end

        local script = string.format([[
            tell application "Finder"
                activate
                select {%s}
            end tell
        ]], table.concat(posixItems, ", "))

        hs.osascript.applescript(script)
    end)
end

function M.openLastFolderInFinder()
    hs.timer.doAfter(0, function()
        local targetDir = lastSelectedDir

        if not targetDir and #undoStack > 0 then
            local lastItem = undoStack[#undoStack].items[1]
            if lastItem and lastItem.src then
                targetDir = lastItem.src:match("^(.*)/[^/]+$")
            end
        end

        if not targetDir or not hs.fs.attributes(targetDir) then
            hs.alert.show("열 수 있는 마지막 폴더 기록이 없습니다.", 1.2)
            return
        end

        os.execute("open " .. shellEscape(targetDir))
    end)
end

-- =========================================================================
-- 6. 초기화: ModeManager 등록 및 OS 저수준 전역 단축키 바인딩
-- =========================================================================

function M.init()
    M.loadConfig()

    if ModeManager then
        ModeManager.register("filer", {
            label = "File Manage 🇺🇸 ABC",
            color = BROWN,
            forceEnglish = true,
            alertMessage = "🟢 파일 관리 모드 ON\n[키]: 이동 | [Shift+키]: 복사 | [Shift단독]: → | [Space]: ← | [/]: 삭제 | [F12]: 목적 폴더 | [ESC]: 종료",
            alertDuration = 2.0,
            onEnter = enterFileManageMode,
            onExit = exitFileManageMode,
        })
    end

    if globalHotkeyTap then
        globalHotkeyTap:stop()
    end

    local shiftSoloPending = false

    globalHotkeyTap = hs.eventtap.new({
        hs.eventtap.event.types.keyDown,
        hs.eventtap.event.types.flagsChanged
    }, function(event)
        if overlayCanvas then
            shiftSoloPending = false
            return false
        end

        local eventType = event:getType()
        local flags = event:getFlags()

        -- [0] 파일 관리 모드에서 Shift 단독 키 처리 -> 오른쪽 화살표
        if eventType == hs.eventtap.event.types.flagsChanged then
            if isFileManageMode then
                if flags.shift and not flags.cmd and not flags.ctrl and not flags.alt then
                    shiftSoloPending = true
                elseif not flags.shift then
                    if shiftSoloPending then
                        shiftSoloPending = false
                        hs.timer.doAfter(0, function()
                            hs.eventtap.keyStroke({}, "right", 0)
                        end)
                    end
                else
                    shiftSoloPending = false
                end
            else
                shiftSoloPending = false
            end
            return false
        end

        if shiftSoloPending then
            shiftSoloPending = false
        end

        local keyCode = event:getKeyCode()

        -- [A] 모드 전환 단축키
        if flags.cmd and not flags.ctrl and flags.alt and not flags.shift and keyCode == hs.keycodes.map["f13"] then
            hs.timer.doAfter(0, function() M.toggleMode() end)
            return true

        -- [B] 공통 조합 단축키
        elseif flags.cmd and flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["/"] then
            M.trigger("move", nil)
            return true

        elseif flags.cmd and flags.ctrl and not flags.alt and flags.shift and keyCode == hs.keycodes.map["/"] then
            M.trigger("copy", nil)
            return true

        elseif flags.cmd and flags.ctrl and flags.alt and not flags.shift and keyCode == hs.keycodes.map["/"] then
            M.trigger("delete", nil)
            return true

        elseif flags.cmd and flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["o"] then
            M.revealInFinder()
            return true

        elseif flags.cmd and flags.ctrl and not flags.alt and flags.shift and keyCode == hs.keycodes.map["z"] then
            hs.timer.doAfter(0, function() M.undoLastAction() end)
            return true

        -- [C] "파일 관리 모드" 활성화 시 단독 키 처리
        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["space"] then
            hs.timer.doAfter(0, function()
                hs.eventtap.keyStroke({}, "left", 0)
            end)
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["escape"] then
            hs.timer.doAfter(0, function() M.toggleMode() end)
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["f12"] then
            M.trigger("move", nil)
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["o"] then
            M.revealInFinder()
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["p"] then
            M.openLastFolderInFinder()
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and not flags.shift and keyCode == hs.keycodes.map["/"] then
            M.trigger("delete", nil)
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt and keyCode == hs.keycodes.map["delete"] then
            hs.timer.doAfter(0, function() M.undoLastAction() end)
            return true

        elseif isFileManageMode and not flags.cmd and not flags.ctrl and not flags.alt then
            local baseChar = getBaseCharFromKeyCode(keyCode)
            if baseChar and destinations[baseChar] then
                local targetRaw = destinations[baseChar]
                if flags.shift then
                    M.trigger("copy", targetRaw)
                else
                    M.trigger("move", targetRaw)
                end
                return true
            end
        end

        return false
    end)

    globalHotkeyTap:start()
end

return M
