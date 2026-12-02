local M = {}
local api, fn = vim.api, vim.fn

function M.prompt(cmd)
  local buf = api.nvim_get_current_buf()
  if vim.bo[buf].buftype ~= '' then
    error('ExplainCode: select code in an editor buffer', 0)
  end

  local mode = fn.mode()
  local visual = mode == 'v' or mode == 'V' or mode == '\22'
  local first, last = fn.getpos("'<"), fn.getpos("'>")
  local kind = fn.visualmode()
  if visual then
    first, last, kind = fn.getpos('v'), fn.getpos('.'), mode
  end

  local line1, line2, lines
  local visual_range = cmd.range == 2 and cmd.line1 == first[2] and cmd.line2 == last[2]
  if visual or cmd.range == 0 or visual_range then
    if first[2] == 0 or last[2] == 0 or kind == '' then
      error('ExplainCode: select code or specify a line range', 0)
    end
    line1, line2 = math.min(first[2], last[2]), math.max(first[2], last[2])
    lines = fn.getregion(first, last, { type = kind })
  else
    line1, line2 = cmd.line1, cmd.line2
    lines = api.nvim_buf_get_lines(buf, line1 - 1, line2, true)
  end

  local code = table.concat(lines, '\n')
  if vim.trim(code) == '' then
    error('ExplainCode: the selected code is empty', 0)
  end
  local short = #lines <= 20 and #code <= 2000
  local path = api.nvim_buf_get_name(buf)
  if path == '' and not short then
    error('ExplainCode: save the buffer before referring to a long selection', 0)
  end
  local location = ('%s:%d-%d'):format(path ~= '' and path or '[No Name]', line1, line2)
  local prompt = '请为我解释这段代码:\n' .. location
  if short then
    prompt = prompt .. '\n\n' .. code
  end
  -- Keep tabs and newlines, but render terminal control bytes as visible text.
  prompt = prompt:gsub('[%z\1-\8\11-\31\127]', fn.strtrans)
  return prompt, short, visual
end

return M
