-- Post config - Custom config after lazy and plugins are initialized

-- Create a custom highlight for Flash, overriding the default
vim.api.nvim_set_hl(0, "FlashLabel", { foreground = "#ffffff", background = "#565d6c" })

-- Vertical help
vim.api.nvim_create_user_command("H", "vertical bo help <args>", { nargs = "?", desc = "Vertical help" })
vim.api.nvim_create_user_command("Help", "vertical bo help <args>", { nargs = "?", desc = "Vertical help" })

-- Sesssion commands
vim.api.nvim_create_user_command(
  "Twid",
  ":source ~/Documents/QuickAccess/Session.vim",
  { desc = "Start Twid's session" }
)
vim.api.nvim_create_user_command(
  "CV",
  ":source ~/Documents/CV/Session.vim",
  { desc = "Start CV editing session" }
)

-- Private, machine-local session commands (optional): ~/.config/ai-private/nvim-*.lua
for _, f in ipairs(vim.fn.glob("~/.config/ai-private/nvim-*.lua", false, true)) do
  local ok, err = pcall(dofile, f)
  if not ok then
    vim.notify("post.lua: failed to load " .. f .. ": " .. tostring(err), vim.log.levels.WARN)
  end
end
