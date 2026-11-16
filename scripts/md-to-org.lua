-- pandoc filter used by migrate_posts_to_org.ts.

-- Put each image in its own block and keep its alt text, which pandoc's org
-- writer drops (publish.el shows the alt text as a caption, like the Next.js
-- site did):
--   ![alt](./foo.jpg)  ->  #+ATTR_HTML: :alt alt
--                          [[./foo.jpg]]
local function is_space(el)
  return el.t == 'Space' or el.t == 'SoftBreak' or el.t == 'LineBreak'
end

local zwsp = pandoc.Str('\u{200B}')

function Para(el)
  -- "1. と 2. は..." would start an Org list.
  local first = el.content[1]
  if first and first.t == 'Str' and first.text:match('^%d+[%.%)]$') then
    el.content:insert(1, zwsp)
  end
  local blocks, buf, found = {}, pandoc.Inlines {}, false
  local function flush()
    while #buf > 0 and is_space(buf[1]) do buf:remove(1) end
    while #buf > 0 and is_space(buf[#buf]) do buf:remove(#buf) end
    if #buf > 0 then table.insert(blocks, pandoc.Para(buf)) end
    buf = pandoc.Inlines {}
  end
  for _, x in ipairs(el.content) do
    if x.t == 'Image' then
      found = true
      flush()
      local alt = pandoc.utils.stringify(x.caption):gsub('\n', ' ')
      local lines = {}
      if alt ~= '' then
        table.insert(lines, '#+ATTR_HTML: :alt ' .. alt)
      end
      -- pandoc puts no blank line between a raw block and the next block;
      -- migrate_posts_to_org.ts adds it so the image is a paragraph of its own.
      table.insert(lines, '[[' .. x.src .. ']]')
      table.insert(blocks, pandoc.RawBlock('org', table.concat(lines, '\n')))
    else
      buf:insert(x)
    end
  end
  if not found then return el end
  flush()
  return blocks
end

-- pandoc's org writer turns ’ … – — into ' ... -- ---, expecting Org to
-- convert them back on export. Keep the original characters instead; the
-- Next.js site showed them as written.
local typographic = { '’', '…', '–', '—' }

function Str(el)
  -- A bare URL would become an Org plain link, which shows the URL
  -- percent-encoded and is inlined when it points to an image. Make it a
  -- link described by the URL as written.
  if el.text:match('^https?://%S+$') then
    -- A link to an image, even with a description, is inlined as the image:
    -- keep it as text.
    if el.text:lower():match('%.png$') or el.text:lower():match('%.jpe?g$')
        or el.text:lower():match('%.gif$') or el.text:lower():match('%.svg$') then
      return pandoc.RawInline('org', '@@html:' .. el.text .. '@@')
    end
    return pandoc.RawInline('org', '[[' .. el.text .. '][' .. el.text .. ']]')
  end
  for _, c in ipairs(typographic) do
    if el.text:find(c, 1, true) then
      return pandoc.RawInline('org', el.text)
    end
  end
end

function Link(el)
  -- [![alt](badge.svg)](url): Org shows an image description as the image.
  if #el.content == 1 and el.content[1].t == 'Image' then
    return pandoc.RawInline('org', '[[' .. el.target .. '][' .. el.content[1].src .. ']]')
  end
  -- Bare URLs inside a link description stay text (see Str).
  el.content = el.content:walk {
    RawInline = function(r)
      local url = r.text:match('^%[%[(https?://%S+)%]%[')
      if url then return pandoc.Str(url) end
    end,
  }
  return el
end

-- Org only recognizes =code=, *bold* etc. after whitespace or a few ASCII
-- characters, so `は=code=を` would be exported literally. Insert a zero-width
-- space at such boundaries, as the Org manual suggests.
local markup = { Code = true, Strong = true, Emph = true, Strikeout = true }

function Inlines(inlines)
  local out = pandoc.Inlines {}
  for i, el in ipairs(inlines) do
    if markup[el.t] then
      local prev = out[#out]
      if prev and (prev.t == 'Str' or prev.t == 'RawInline') and not prev.text:match('[%-%(\'"{]$') then
        out:insert(zwsp)
      end
      out:insert(el)
      local nxt = inlines[i + 1]
      if nxt and (nxt.t == 'Str' or nxt.t == 'RawInline') and not nxt.text:match('^[%-%.,:!%?;\'"%)}%[\\]') then
        out:insert(zwsp)
      end
    else
      out:insert(el)
    end
  end
  return out
end

-- =code= cannot start or end with whitespace in Org.
function Code(el)
  el.text = el.text:match('^%s*(.-)%s*$')
  return el
end
