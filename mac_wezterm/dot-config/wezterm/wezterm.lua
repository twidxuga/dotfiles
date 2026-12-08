-- Pull in the wezterm API
local wezterm = require 'wezterm'

-- This will hold the configuration.
local config = wezterm.config_builder()

config.color_scheme = 'nord'
config.font = wezterm.font 'DejaVuSansM Nerd Font Mono'
-- config.font = wezterm.font 'CommitMono Nerd Font Mono'
-- config.font = wezterm.font 'CodeNewRoman Nerd Font Mono'
-- config.font_size = 10.4
config.font_size = 17.0
config.enable_tab_bar = false
config.window_padding = {
  left = 0,
  right = 0,
  top = 0,
  bottom = 0,
}
-- config.window_decorations = "NONE"
config.warn_about_missing_glyphs = false
-- macos normal alt behaviour
config.send_composed_key_when_left_alt_is_pressed = true

-- Aditional maps for mac
config.keys = {
 -- consistency with Karabiner's remaps
 {
   key = '3',
   mods = 'OPT',
   action = wezterm.action { SendString = "#" },
 },
 -- vim pasting in insert mode
 {
   key = 'p',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="p", mods='ALT' },
 },
 {
   key = 'P',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="P", mods='ALT' },
 },
 -- vim moving in insert mode
 {
   key = 'h',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="h", mods='ALT' },
 },
 {
   key = 'j',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="j", mods='ALT' },
 },
 {
   key = 'k',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="k", mods='ALT' },
 },
 {
   key = 'l',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="l", mods='ALT' },
 },
 -- Shell repeat last command 
 {
   key = '.',
   mods = 'CMD',
   action = wezterm.action.SendKey { key=".", mods='ALT' },
 },
 -- tmux vertical and horizontal zoom 
 {
   key = 'y',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="y", mods='ALT' },
 },
 {
   key = 'x',
   mods = 'CMD',
   action = wezterm.action.SendKey { key="x", mods='ALT' },
 },
 -- vim new line after/before (NOTE \x1b is the ALT key, equivalent to the above)
 {
   key = 'o',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bo" },
 },
 {
   key = 'O',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bO" },
 },
 --  vim additional actions
 {
   key = 'a',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1ba" },
 },
 {
   key = 'A',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bA" },
 },
 {
   key = 'e',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1ba" },
 },
 {
   key = 'w',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bw" },
 },
 {
   key = 'I',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bI" },
 },
 -- shell forwar/backward/delete workd
 {
   key = 'b',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bb" },
 },
 {
   key = 'f',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bf" },
 },
 {
   key = 'd',
   mods = 'CMD',
   action = wezterm.action { SendString = "\x1bd" },
 },
}

-- Open URLs that terminal programs hand to $BROWSER (~/Scripts/url-forward).
-- url-forward emits OSC 1337 SetUserVar=open-url=<base64(url)>; whichever WezTerm
-- shows the pane opens it. Over SSH that is the laptop's WezTerm (its own config);
-- here, on the Mac, this opens it in the Mac's default browser. http(s) only, and
-- the url is passed as one argv (never a shell string). A repeat of the same url
-- within 2s is dropped so several windows attached to one session open it once.
local last_open_url, last_open_at = nil, 0
wezterm.on("user-var-changed", function(window, pane, name, value)
  if name ~= "open-url" or not value:match("^https?://") then
    return
  end
  local now = os.time()
  if value == last_open_url and (now - last_open_at) < 2 then
    return
  end
  last_open_url, last_open_at = value, now
  wezterm.background_child_process({ "/usr/bin/open", value })
end)

-- and finally, return the configuration to wezterm
return config
