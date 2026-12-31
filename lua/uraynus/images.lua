-- Plots as real images, through snacks.nvim (kitty graphics protocol).
--
-- snacks draws an image as rows of placeholder characters in its own virtual lines. Those
-- rows are taken over here and shown as part of the cell's output (output.lua), so an image
-- sits between the text above it and the buttons below it, in every window.
local ui = require("uraynus.ui")
local config = require("uraynus.config")

local M = {}

local api = vim.api

--- The rows snacks made for an image; its own marks are removed.
local function take_rows(placement)
  local rows = {}
  for _, id in ipairs(placement.eids) do
    local mark = api.nvim_buf_get_extmark_by_id(placement.buf, placement.ns, id, { details = true })
    local d = mark[3] or {}
    if d.virt_text and #(d.virt_lines or {}) == 0 then
      rows[#rows + 1] = d.virt_text -- a very small image
    end
    vim.list_extend(rows, d.virt_lines or {})
    api.nvim_buf_del_extmark(placement.buf, placement.ns, id)
  end
  placement.eids = {}
  return rows
end

--- Create, resize and remove the images of a cell so they match its output.
---@param cs uraynus.CellState
---@param width integer columns of the text area
---@param redraw fun() called when an image is ready
function M.update(buf, cs, width, redraw)
  local wanted = {}
  if ui.images_supported() then
    for _, img in ipairs((cs.rendered or {}).images or {}) do
      wanted[img.path] = true
    end
  end
  cs.images = cs.images or {}
  for path, image in pairs(cs.images) do
    if not wanted[path] then
      image.placement:close()
      cs.images[path] = nil
    end
  end
  local max_width = math.max(math.min(config.image_max_width, width - 1), 10)
  for path in pairs(wanted) do
    local image = cs.images[path]
    if not image then
      image = { rows = {} }
      cs.images[path] = image
      image.placement = Snacks.image.placement.new(buf, path, {
        pos = { 1, 0 },
        inline = true,
        max_height = config.image_max_height,
        max_width = max_width,
        on_update = function(placement)
          image.rows = take_rows(placement)
          redraw()
        end,
      })
    elseif image.placement.opts.max_width ~= max_width then
      image.placement.opts.max_width = max_width
      image.placement:update()
    end
  end
end

--- The rows of one image of a cell's output, or nil while the terminal doesn't have it yet.
---@param image {path: string}
---@return table[]? virtual lines
function M.rows(cs, image)
  local shown = (cs.images or {})[image.path]
  return shown and #shown.rows > 0 and shown.rows or nil
end

function M.close(cs)
  for _, image in pairs(cs.images or {}) do
    image.placement:close()
  end
  cs.images = nil
end

return M
