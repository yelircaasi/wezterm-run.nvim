local helpers = require("wezterm-run.helpers")

local M = {}

--- Get the visual selection as a string.
--- Works in both visual mode (live) and after leaving visual mode ('' mark pair).
---@return string
function M.get_visual_selection()
	print("CALLING selection.get_visual_selection")
	local mode = vim.fn.mode()
	local start_pos, end_pos

	if mode == "v" or mode == "V" or mode == "\22" then
		-- Called via <Cmd> mapping: still in visual mode, marks not set yet.
		-- 'v' is the anchor point, '.' is the cursor (either can be the "start").
		start_pos = vim.fn.getpos("v")
		end_pos = vim.fn.getpos(".")
		-- Normalise so start_pos is always the earlier position
		if start_pos[2] > end_pos[2] or (start_pos[2] == end_pos[2] and start_pos[3] > end_pos[3]) then
			start_pos, end_pos = end_pos, start_pos
		end
	else
		-- Called after visual mode was exited normally; marks are reliable.
		start_pos = vim.fn.getpos("'<")
		end_pos = vim.fn.getpos("'>")
		if start_pos[2] == 0 then
			return ""
		end
	end

	local start_line = start_pos[2] - 1
	local start_col = start_pos[3] - 1
	local end_line = end_pos[2] - 1
	local end_col = end_pos[3]

	local line_len = #vim.api.nvim_buf_get_lines(0, end_line, end_line + 1, true)[1]
	end_col = math.min(end_col, line_len)

	local lines = vim.api.nvim_buf_get_text(0, start_line, start_col, end_line, end_col, {})
	return table.concat(lines, "\n")
end

--- If in normal mode, check for treesitter and if it is available,
---   send current 'block'; otherwise fall back to sending line.
function M.get_current_block()
	print("CALLING selection.get_current_block")
	-- Attempt markdown first
	local code, lang, _ = M.get_code_inside_markdown_block()
	if code then
		return code
	end

	-- Attempt treesitter next
	local ok, node = pcall(vim.treesitter.get_node)
	if ok and node then
		-- Walk up the tree to find a meaningful top-level block:
		--   a statement, definition, declaration, or expression at the root's
		--   direct child level.
		-- These type fragments cover most languages' top-level constructs.
		local block_types = {
			-- generic
			"block",
			"chunk",
			"body",
			-- statements / definitions
			"function_definition",
			"function_declaration",
			"method_definition",
			"class_definition",
			"class_declaration",
			"if_statement",
			"for_statement",
			"while_statement",
			"do_statement",
			"try_statement",
			"with_statement",
			"match_statement",
			"return_statement",
			"expression_statement",
			-- Lua-specific
			"local_function",
			"local_variable_declaration",
			"assignment_statement",
			-- Python-specific
			"decorated_definition",
			-- Rust-specific
			"impl_item",
			"function_item",
			"struct_item",
			"enum_item",
			"mod_item",
			-- Haskell-specific
			"function",
			"type_signature",
		}

		local block_type_set = {}
		for _, t in ipairs(block_types) do
			block_type_set[t] = true
		end

		-- Walk upward; stop when the parent is the root (depth 1 node) or we hit a recognised block type, whichever comes first.
		local candidate = node
		local parent = candidate:parent()
		while parent do
			local grandparent = parent:parent()
			if block_type_set[candidate:type()] and (grandparent == nil or grandparent:parent() == nil) then
				break
			end
			-- Also stop if the parent is the root: candidate is already top-level.
			if grandparent == nil then
				candidate = parent
				break
			end
			candidate = parent
			parent = grandparent
		end

		local start_row, start_col, end_row, end_col = candidate:range()
		local lines = vim.api.nvim_buf_get_text(0, start_row, start_col, end_row, end_col, {})
		if #lines > 0 then
			return table.concat(lines, "\n")
		end
	end

	-- Treesitter unavailable or returned nothing: fall back to current line.
	local line = vim.api.nvim_get_current_line()
	return line
end

--- Get the code inside the fenced code block containing the cursor.
--- Only meaningful in markdown-ish buffers. Returns nil + filetype hint
--- if the cursor is not inside a fenced code block.
---@return string|nil code        The extracted code (without fence lines)
---@return string|nil ft          Language identifier from the fence info string
---@return integer|nil start_row  Buffer row (0-indexed) just after the opening fence
function M.get_code_inside_markdown_block()
	print("CALLING selection.get_code_inside_markdown_block")

	local bufnr = vim.api.nvim_get_current_buf()
	local filetype = vim.bo[bufnr].filetype
	if filetype ~= "markdown" and filetype ~= "markdown.mdx" and filetype ~= "rmd" then
		return nil, nil, nil
	end

	local cursor = vim.api.nvim_win_get_cursor(0)
	local row = cursor[1] - 1 -- 0-indexed
	local total_lines = vim.api.nvim_buf_line_count(bufnr)

	-- Find the opening fence at or above the cursor.
	local open_idx = nil
	local fence_char = nil
	local fence_len = nil
	local lang = nil

	-- If the cursor is *on* the opening fence line, we still want to treat
	-- the block as starting below it; scan upward from the cursor.
	for i = row, 0, -1 do
		local line = vim.api.nvim_buf_get_lines(bufnr, i, i + 1, true)[1] or ""
		local ch, len, info = line:match("^%s*(`+)%s*([%w%+%._%-]*)%s*$")
		if ch and #ch >= 3 then
			open_idx = i
			fence_char = ch:sub(1, 1)
			fence_len = #ch
			lang = (info ~= "" and info) or nil
			break
		end
	end
	if not open_idx then
		return nil, nil, nil
	end

	-- Find the matching closing fence below.
	local close_idx = nil
	for i = open_idx + 1, total_lines - 1 do
		local line = vim.api.nvim_buf_get_lines(bufnr, i, i + 1, true)[1] or ""
		local ch, len = line:match("^%s*(`+)%s*$")
		if ch and #ch >= fence_len and ch:sub(1, 1) == fence_char then
			close_idx = i
			break
		end
	end
	-- Unterminated fence: treat end-of-buffer as the closing point.
	if not close_idx then
		close_idx = total_lines - 1
	end

	-- Cursor must be strictly between the fences.
	if row <= open_idx or row >= close_idx then
		return nil, nil, nil
	end

	local code_lines = vim.api.nvim_buf_get_lines(bufnr, open_idx + 1, close_idx, false)
	return table.concat(code_lines, "\n"), lang, open_idx + 1
end

return M
