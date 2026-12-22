# KOReader plugin authoring notes (for this project)

Target: jailbroken **Kindle Paperwhite 3**, KOReader **v2026.07.1**, 6" e-ink
300ppi, **finger touch only**, **no audio/speaker/vibration**, **no Bluetooth**,
WiFi only, ~512 MB RAM, 32-bit ARM, **LuaJIT (Lua 5.1 syntax)**.

## Structure
A plugin is a folder `plugins/<name>.koplugin/` with:
- `_meta.lua` → `return { name="x", fullname=_("X"), description=_("…") }`
- `main.lua` → a `WidgetContainer:extend{ name="x" }` that returns the class.

Proven skeleton (see the working `thedaily.koplugin` and `thedesk.koplugin`
in this repo — read them as your reference):
```lua
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Dispatcher = require("dispatcher")
local _ = require("gettext")
local X = WidgetContainer:extend{ name="x", is_doc_only=false }
function X:onDispatcherRegisterActions()
  Dispatcher:registerAction("x_do", {category="none", event="XDo", title=_("X"), general=true})
end
function X:init()
  self:onDispatcherRegisterActions()
  self.ui.menu:registerToMainMenu(self)
end
function X:addToMainMenu(items)
  items.x = { text=_("X"), sorting_hint="tools", callback=function() self:open() end }
end
return X
```

## Building blocks (all verified available)
- Menus/UI: `ui/widget/menu` (full-screen list), `ui/widget/inputdialog`
  (fullscreen text editor: `allow_newline=true, fullscreen=true`, read with
  `dialog:getInputText()`), `ui/widget/infomessage`, `ui/widget/textviewer`,
  `ui/widget/buttondialog`.
- Open a document: `require("apps/reader/readerui"):showReader(path)`.
- File browser: `require("apps/filemanager/filemanager")` →
  `:showFiles(path)` or `.instance:reinit(path)`.
- Network: `require("ui/network/manager"):runWhenOnline(cb)` ensures WiFi then
  runs cb. Wrap network+UI work in `require("ui/trapper"):wrap(function() … end)`
  and show progress with `Trapper:info("…")`.
- HTTP: `require("socket.http")`; for https `pcall(require,"ssl.https")` and use
  that module's `.request`. Use `ltn12` sinks. (Copy `http_do` from thedaily.)
- JSON: `require("rapidjson")` (`.encode` / `.decode`), wrapped in pcall.
- Settings: `require("luasettings"):open(path)` → `:isTrue/:toggle/:flush/:readSetting/:saveSetting`.
- Timers/scheduling: `UIManager:scheduleIn(seconds, fn)`, `UIManager:unschedule(fn)`,
  `UIManager:nextTick(fn)`. (No audio — a timer can only update the screen.)
- Device/screen: `require("device").screen` → `:getWidth()/:getHeight()`.

## AI (Anthropic) — never hardcode a key
Read the ai block from the on-device config (reuse The Daily's at
`/mnt/us/apps/thedaily/config.lua`, or your own `/mnt/us/apps/<app>/config.lua`).
Anthropic Messages API:
- POST `https://api.anthropic.com/v1/messages`
- headers: `x-api-key: <key>`, `anthropic-version: 2023-06-01`, `content-type: application/json`
- body: `{ model, max_tokens, system, messages=[{role="user",content=…}] }`
- reply text: `parsed.content[1].text`
Model id to default to: `claude-haiku-5-5`. (Copy `aiBrief`/`http_do` from thedaily.)

## e-ink manners
Avoid rapid animation. A 1 Hz countdown is acceptable but causes partial
refreshes; do a full refresh sparingly. Keep layouts high-contrast and large.

## Validate before you finish
```
luajit -bg plugins/<name>.koplugin/main.lua /dev/null   # must succeed silently
luajit -bg plugins/<name>.koplugin/_meta.lua /dev/null
```
Do **not** run git. Do **not** edit files outside your own plugin folder.
