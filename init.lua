local api = raymp.api
local Path = api.Path
local ma_bg = nil
local theme = nil
local use_shared_theme = false

local LoadingSpinner = api.LoadingSpinner

if api.getOs() == api.PlatformType.Windows then
    LYRICS_SAVED_PATH = Path.new():getHomePath() .. "\\.rmp\\plugins\\lyricaly\\lyrics\\"
else
    LYRICS_SAVED_PATH = Path.new():getHomePath() .. "/.rmp/plugins/lyricaly/lyrics/"
end

local lyricsState = {
    currentSong = nil,
    lyricsData = nil,
    parsedLyrics = {},
    exists = false,
    isDownloading = false,
    downloadingSongName = nil,
    currentPositionMin = 0,
    currentPositionSec = 0,
    lastPositionMs = 0,
    scrollOffset = 0,
    targetScrollOffset = 0,
    smoothScrollEnabled = true,
}

local function fmt_time(sec)
    sec = tonumber(sec) or 0
    local m = math.floor(sec / 60)
    local s = math.floor(sec % 60)
    return m, s
end

local path = Path.new(LYRICS_SAVED_PATH)

local function checkIsTheLyricsDirectoryExists()
    if not path:exists() then
        path:makeDir()
    end
end

local function sanitizeFilename(filename)
    if not filename then return "" end
    local sanitized = filename:gsub("'", ""):gsub('"', ''):gsub('<', ''):gsub('>', ''):gsub(':', ''):gsub('|', ''):gsub(
        '?', ''):gsub('*', '')
    sanitized = sanitized:gsub("^%s+", ""):gsub("%s+$", "")
    return sanitized
end

local function checkIfLyricsExists(songName)
    if songName then
        local sanitizedSongName = sanitizeFilename(songName)
        for _, file in ipairs(path:listDir()) do
            if sanitizedSongName .. ".lrc" == file.name then
                return true
            end
        end
        return false
    else
        return false
    end
end

local function parseLrcFile(content)
    local lyrics = {}
    for line in content:gmatch("[^\r\n]+") do
        local min, sec, ms, text = line:match("%[(%d+):(%d+)%.(%d+)%](.+)")
        if min and sec and text then
            local timeInMs = (tonumber(min) * 60 + tonumber(sec)) * 1000 + tonumber(ms) * 10
            table.insert(lyrics, { time = timeInMs, text = text:match("^%s*(.-)%s*$") }) -- Trim whitespace
        end
    end
    table.sort(lyrics, function(a, b) return a.time < b.time end)
    return lyrics
end

local function loadLyrics(songName)
    local sanitizedSongName = sanitizeFilename(songName)
    local lyricsFilePath = LYRICS_SAVED_PATH .. sanitizedSongName .. ".lrc"
    local file = io.open(lyricsFilePath, "r")
    if file then
        local content = file:read("*all")
        file:close()
        return content
    end
    return nil
end

local function urlEncode(str)
    if str then
        str = string.gsub(str, "\n", "\r\n")
        str = string.gsub(str, "([^%w _%%%-%.~])",
            function(c) return string.format("%%%02X", string.byte(c)) end)
        str = string.gsub(str, " ", "+")
    end
    return str
end

local function normalizeString(str)
    if not str then return "" end
    return str:lower():gsub("[%p%s]+", ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function stringSimilarity(s1, s2)
    s1 = normalizeString(s1)
    s2 = normalizeString(s2)

    local len1, len2 = #s1, #s2
    if len1 == 0 then return len2 == 0 and 1 or 0 end
    if len2 == 0 then return 0 end

    local matrix = {}
    for i = 0, len1 do
        matrix[i] = {}
        for j = 0, len2 do
            if i == 0 then
                matrix[i][j] = j
            elseif j == 0 then
                matrix[i][j] = i
            else
                local cost = s1:byte(i) == s2:byte(j) and 0 or 1
                matrix[i][j] = math.min(
                    matrix[i - 1][j] + 1,       -- deletion
                    matrix[i][j - 1] + 1,       -- insertion
                    matrix[i - 1][j - 1] + cost -- substitution
                )
            end
        end
    end

    local distance = matrix[len1][len2]
    local maxLen = math.max(len1, len2)
    return 1 - (distance / maxLen)
end

local function downloadLyrics(songName)
    if lyricsState.isDownloading then return end

    lyricsState.isDownloading = true
    lyricsState.downloadingSongName = songName

    local artist, title = songName:match("(.+)%s*-%s*(.+)")
    if not artist or not title then
        title = songName
        artist = ""
    end

    local tempJsonPath = LYRICS_SAVED_PATH .. songName .. ".json.tmp"
    local sentinelPath = LYRICS_SAVED_PATH .. songName .. ".sentinel"
    os.remove(tempJsonPath)
    os.remove(sentinelPath)

    local url = string.format("https://lrclib.net/api/search?artist_name=%s&track_name=%s",
        urlEncode(artist), urlEncode(title))

    local command = string.format("curl -sL '%s' -o '%s' && touch '%s' &", url, tempJsonPath, sentinelPath)
    os.execute(command)
end

local function getCurrentLyricIndex(parsedLyrics, currentTimeMs)
    if not parsedLyrics or #parsedLyrics == 0 then
        return nil
    end
    local currentIndex = nil
    for i, lyric in ipairs(parsedLyrics) do
        if currentTimeMs >= lyric.time then
            currentIndex = i
        else
            break
        end
    end
    return currentIndex
end

local function calculateScrollOffset(parsedLyrics, currentTimeMs, currentIdx)
    if not currentIdx or currentIdx <= 0 or #parsedLyrics == 0 then
        return (currentIdx or 1) - 1, 0
    end
    local currentLyric = parsedLyrics[currentIdx]
    local nextLyric = parsedLyrics[currentIdx + 1]
    if not nextLyric or currentLyric.time > nextLyric.time then
        return currentIdx - 1, 0
    end
    local timeSinceCurrent = currentTimeMs - currentLyric.time
    local durationToNext = nextLyric.time - currentLyric.time
    if durationToNext <= 0 then
        return currentIdx - 1, 0
    end
    local progress = math.min(timeSinceCurrent / durationToNext, 1.0)
    return currentIdx - 1 + progress, progress
end

local function wrapText(text, maxWidth)
    if maxWidth <= 0 then
        return { text }
    end
    local lines = {}
    local currentLine = ""
    for word in text:gmatch("%S+") do
        if #word > maxWidth then
            if currentLine ~= "" then
                table.insert(lines, currentLine)
                currentLine = ""
            end
            for i = 1, #word, maxWidth do
                table.insert(lines, word:sub(i, i + maxWidth - 1))
            end
        else
            local testLine = currentLine == "" and word or currentLine .. " " .. word

            if #testLine <= maxWidth then
                currentLine = testLine
            else
                if currentLine ~= "" then
                    table.insert(lines, currentLine)
                end
                currentLine = word
            end
        end
    end
    if currentLine ~= "" then
        table.insert(lines, currentLine)
    end
    if #lines == 0 and text ~= "" then
        lines = { text }
    end
    return lines
end

local function writeWrappedText(vt, x, y, text, maxWidth, fg, bg, style)
    local lines = wrapText(text, maxWidth)
    for i, line in ipairs(lines) do
        vt:writeText(x, y + i - 1, line, fg, ma_bg, style)
    end
    return #lines
end

local function drawLyricsSmoothly(vt, x, y, xx, yy)
    local centerY = math.floor((y + yy) / 2)
    local maxWidth = xx - x
    local currentTimeMs = (lyricsState.currentPositionMin * 60 + lyricsState.currentPositionSec) * 1000
    local currentIdx = getCurrentLyricIndex(lyricsState.parsedLyrics, currentTimeMs)
    local targetOffset, progress
    if lyricsState.smoothScrollEnabled and currentIdx then
        targetOffset, progress = calculateScrollOffset(lyricsState.parsedLyrics, currentTimeMs, currentIdx)
        lyricsState.targetScrollOffset = targetOffset
        lyricsState.scrollOffset = lyricsState.scrollOffset * 0.85 + lyricsState.targetScrollOffset * 0.15
    else
        lyricsState.scrollOffset = (currentIdx or 1) - 1

        progress = 0
    end
    local colors = {
        current = { fg = (theme and api.colorFromHex(theme.Highlight)) or api.FGColors.Brights.Yellow, style = api.TextStyle.Italic },
        upcoming = { fg = (theme and api.colorFromHex(theme.PrimaryContent)) or api.FGColors.Brights.White, style = api.TextStyle.Bold },
        next = { fg = (theme and api.colorFromHex(theme.SecondaryContent)) or api.FGColors.Brights.White, style = api.TextStyle.Normal },
        previous = { fg = (theme and api.colorFromHex(theme.AccentElements)) or api.FGColors.NoBrights.White, style = api.TextStyle.Dim },
        far = { fg = (theme and api.colorFromHex(theme.MutedElements)) or api.FGColors.Brights.Blue, style = api.TextStyle.Dim }
    }

    local bg = nil

    for i, lyric in ipairs(lyricsState.parsedLyrics) do
        local position = (i - 1) - lyricsState.scrollOffset
        local screenY = centerY + math.floor(position * 2)
        if screenY >= y + 2 and screenY <= yy - 2 then
            local fg, style, prefix
            prefix = "  "
            if i == currentIdx then
                fg, style = colors.current.fg, colors.current.style
                prefix = "▶ "
            elseif i == (currentIdx and currentIdx + 1) then
                if progress > 0.65 then
                    fg, style = colors.upcoming.fg, colors.upcoming.style
                else
                    fg, style = colors.next.fg, colors.next.style
                end
            elseif i == (currentIdx and currentIdx - 1) then
                fg, style = colors.previous.fg, colors.previous.style
            else
                fg, style = colors.far.fg, colors.far.style
            end
            writeWrappedText(vt, x, screenY, prefix .. lyric.text, maxWidth - 2, fg, bg, style)
        end
    end
end

local loadingSpinner = nil

return function(x, y, xx, yy)
    checkIsTheLyricsDirectoryExists()

    theme = raymp:getTheme()
    if theme then
        ma_bg = api.colorFromHex(theme.BackGround, api.BG)
    end

    local added = false
    raymp:onTemplate(function(template)
        if template then
            -- TODO: make it flexible and not hardcoded
            local titleColor = (theme and api.colorFromHex(theme.TitleText, api.FG)) or
                api.FGColors.Brights.Red
            local bgColor = (theme and api.colorFromHex(theme.TitleBackGround, api.BG)) or
                api.colorFromHex("#000000", api.BG)
            template[1].children[2].title = {
                type = "Text",
                value = "[ Lyrics ]",
                foregroundColor = titleColor,
                backgroundColor = bgColor,

            }
        end
    end)

    raymp:onSound(function(sound)
        if not sound then
            lyricsState.currentSong = nil
            lyricsState.parsedLyrics = {}
            lyricsState.exists = false
            lyricsState.isDownloading = false
            return
        end
        local currTrack = sound:getCurrentTrack()
        local position = sound:getPosition()
        lyricsState.currentPositionMin, lyricsState.currentPositionSec = fmt_time(position)
        local positionMs = position * 1000
        if currTrack and currTrack ~= lyricsState.currentSong then
            local songName = currTrack:match("([^/%\\]+)%.%w+$") or currTrack
            lyricsState.currentSong = currTrack
            lyricsState.parsedLyrics = {}
            lyricsState.scrollOffset = 0
            lyricsState.targetScrollOffset = 0
            lyricsState.exists = false
            lyricsState.isDownloading = false

            if checkIfLyricsExists(songName) then
                local content = loadLyrics(songName)
                if content then
                    lyricsState.lyricsData = content
                    lyricsState.parsedLyrics = parseLrcFile(content)
                    lyricsState.exists = true
                end
            else
                downloadLyrics(songName)
            end
            local newIdx = getCurrentLyricIndex(lyricsState.parsedLyrics, positionMs)
            lyricsState.scrollOffset = (newIdx or 1) - 1
            lyricsState.targetScrollOffset = lyricsState.scrollOffset
        end
        lyricsState.lastPositionMs = positionMs
    end)
    local centerY = math.floor((y + yy) / 2) - 1
    local maxWidth = xx - x

    if lyricsState.isDownloading then
        local sentinelPath = LYRICS_SAVED_PATH .. lyricsState.downloadingSongName .. ".sentinel"
        local sentinelFile = io.open(sentinelPath, "r")

        if sentinelFile then
            sentinelFile:close()
            os.remove(sentinelPath)

            local tempJsonPath = LYRICS_SAVED_PATH .. lyricsState.downloadingSongName .. ".json.tmp"
            local jsonFile = io.open(tempJsonPath, "r")

            if jsonFile then
                local jsonContent = jsonFile:read("*a")
                jsonFile:close()

                local syncedLyrics = nil
                local trackName = nil
                local artistName = nil

                if jsonContent:match("%[") then -- If it's an array of results
                    local firstResult = jsonContent:match("%[%s*({[^}]-})")
                    if firstResult then
                        syncedLyrics = firstResult:match('"syncedLyrics"%s*:%s*"([^"]*)"')
                        if not syncedLyrics or syncedLyrics == "" or syncedLyrics == "null" then
                            syncedLyrics = firstResult:match('"plainLyrics"%s*:%s*"([^"]*)"')
                        end
                        trackName = firstResult:match('"trackName"%s*:%s*"([^"]*)"')
                        artistName = firstResult:match('"artistName"%s*:%s*"([^"]*)"')
                    end
                else -- Direct result (object)
                    syncedLyrics = jsonContent:match('"syncedLyrics"%s*:%s*"([^"]*)"')
                    if not syncedLyrics or syncedLyrics == "" or syncedLyrics == "null" then
                        syncedLyrics = jsonContent:match('"plainLyrics"%s*:%s*"([^"]*)"')
                    end
                    trackName = jsonContent:match('"trackName"%s*:%s*"([^"]*)"')
                    artistName = jsonContent:match('"artistName"%s*:%s*"([^"]*)"')
                end

                if syncedLyrics and syncedLyrics ~= "" and syncedLyrics ~= "null" and trackName then
                    local originalArtist, originalTitle = lyricsState.downloadingSongName:match("(.+)%s*-%s*(.+)")
                    if not originalArtist or not originalTitle then
                        originalTitle = lyricsState.downloadingSongName
                        originalArtist = ""
                    end

                    local titleSimilarity = stringSimilarity(originalTitle, trackName)
                    local artistSimilarity = stringSimilarity(originalArtist or "", artistName or "")

                    if titleSimilarity >= 0.7 then
                        local unescapedLyrics = syncedLyrics:gsub("\\n", "\n"):gsub("\\r", "\r"):gsub('\\"', '"'):gsub(
                            "\\\\", "\\")

                        local sanitizedSongName = sanitizeFilename(lyricsState.downloadingSongName)
                        local lrcPath = LYRICS_SAVED_PATH .. sanitizedSongName .. ".lrc"
                        local lrcFile = io.open(lrcPath, "w")
                        if lrcFile then
                            lrcFile:write(unescapedLyrics)
                            lrcFile:close()

                            local currentSongName = lyricsState.currentSong:match("([^/%\\]+)%.%w+$") or
                                lyricsState.currentSong
                            if sanitizedSongName == sanitizeFilename(currentSongName) then
                                lyricsState.lyricsData = unescapedLyrics
                                lyricsState.parsedLyrics = parseLrcFile(unescapedLyrics)
                                lyricsState.exists = true
                            end
                        end
                    else
                        print("Lyrics found but don't match the requested song. Title similarity: " .. titleSimilarity)
                    end
                end

                os.remove(tempJsonPath)
            end
            lyricsState.isDownloading = false
            lyricsState.downloadingSongName = nil
        end
    end

    if lyricsState.parsedLyrics and #lyricsState.parsedLyrics > 0 then
        drawLyricsSmoothly(raymp, x, y, xx, yy)
        loadingSpinner = nil
    else
        if lyricsState.isDownloading then
            if not loadingSpinner then
                -- TODO: spinner bg color

                local spinnerColor = (theme and api.colorFromHex(theme.Highlight)) or api.FGColors.Brights
                    .Yellow
                loadingSpinner = LoadingSpinner.new(x, centerY, spinnerColor,
                    api.colorFromHex(theme and theme.TitleBackGround, api.BG), raymp)
                loadingSpinner:setText("Searching for lyrics... ")
                loadingSpinner:setPattern(api.AnimationPatterns.BrailleSpiral)
            end
            loadingSpinner.y = centerY
            loadingSpinner:nextFrame()
        else
            loadingSpinner = nil
            local statusMsg = "No lyrics available"
            local statusColor = (theme and api.colorFromHex(theme.AccentElements)) or
                api.FGColors.NoBrights.Yellow
            writeWrappedText(raymp, x, centerY, statusMsg, maxWidth, statusColor)
        end
    end

    local statusColor = lyricsState.exists and
        ((theme and api.colorFromHex(theme.PrimaryContent)) or api.FGColors.Brights.Green) or
        ((theme and api.colorFromHex(theme.AccentElements)) or api.FGColors.Brights.Red)
    local statusText = lyricsState.exists and " " or "✗ No lyrics found"
    if not lyricsState.exists and not lyricsState.currentSong then
        statusText = "" -- Don't show status if no song is playing
    end
    writeWrappedText(raymp, x, yy - 2, statusText, maxWidth, statusColor)
end
