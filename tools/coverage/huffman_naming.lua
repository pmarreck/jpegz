-- huffman_naming.lua CR JPEGZ MASTER ROUNDS PROFILE FIXTURE...
--
-- How well jpegz's table-damage finding names the damage (section_watch.zig,
-- table_repair.zig). For each round, corruption-reader's PROFILE (e.g.
-- jpeg_huffman_byte: one byte of one main-image Huffman table) damages
-- FIXTURE; the changed byte is found by comparing with the original, the
-- table holding it from a DHT walk of the original, and jpegz's report is
-- classified:
--   exact      a "decoding stopped" finding names that table, and every byte
--              its repair names is one the profile changed
--   table      it names that table, but another byte
--   ambiguous  edits to several tables fit equally, the damaged one among
--              them, and the finding says which is not determined
--   other      it names another table (or lists tables without a repair)
--   no-stop    rejected without a stop finding (sparse damage: each failing
--              interval reports its own fault)
--   accepted   jpegz calls the file valid (the byte may be unused by the data)
-- Prints one TSV row per fixture and a total; NAMING_VERBOSE=1 also prints,
-- on stderr, each case whose stop names another table or byte. LuaJIT, no
-- dependencies.

local cr, jpegz, master, rounds, profile = arg[1], arg[2], arg[3], tonumber(arg[4]), arg[5]
assert(cr and jpegz and master and rounds and profile and arg[6], "usage: huffman_naming.lua CR JPEGZ MASTER ROUNDS PROFILE FIXTURE...")

local function slurp(path)
  local f = assert(io.open(path, "rb")); local s = f:read("a"); f:close(); return s
end

local function sh(cmd)
  local p = assert(io.popen(cmd)); local out = p:read("a"); p:close(); return out
end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- Every Huffman table of the main image: {class, id, first, last} with
-- first the Tc/Th byte and last the final symbol (0-based offsets), walking
-- segments by length and skipping entropy-coded data.
local tables = function(d)
  local out, pos = {}, 3
  while pos + 3 <= #d do
    if d:byte(pos) ~= 0xFF then break end
    local m = d:byte(pos + 1)
    if m == 0xD9 then break end
    if m == 0xD8 or m == 0x01 or (m >= 0xD0 and m <= 0xD7) then
      pos = pos + 2
    else
      local len = d:byte(pos + 2) * 256 + d:byte(pos + 3)
      if m == 0xC4 then
        local q, stop = pos + 4, pos + 2 + len
        while q + 16 < stop do
          local total = 0
          for k = 1, 16 do total = total + d:byte(q + k) end
          local tcth = d:byte(q)
          out[#out + 1] = { class = math.floor(tcth / 16), id = tcth % 16, first = q - 1, last = q + 16 + total - 1 }
          q = q + 17 + total
        end
      end
      pos = pos + 2 + len
      if m == 0xDA then
        while pos < #d and not (d:byte(pos) == 0xFF and d:byte(pos + 1) ~= 0 and (d:byte(pos + 1) < 0xD0 or d:byte(pos + 1) > 0xD7)) do pos = pos + 1 end
      end
    end
  end
  return out
end

local classes = { "exact", "table", "ambiguous", "other", "no-stop", "accepted" }
-- Of the exact names, those from the scan-end form, and those that also
-- pass the candidate tightenings (every interval decodes, edit unique).
local extras = { "scan_end_exact", "scan_end_exact_full_unique" }
local total = {}
for _, c in ipairs(classes) do total[c] = 0 end
for _, c in ipairs(extras) do total[c] = 0 end
local tmp = os.getenv("NAMING_CASE") or "huffman_naming_case.jpg"
-- NAMING_VERBOSE=1 prints each case whose stop names another table or byte.
local verbose = os.getenv("NAMING_VERBOSE") == "1"
print("fixture\trounds\t" .. table.concat(classes, "\t") .. "\t" .. table.concat(extras, "\t"))
for i = 6, #arg do
  local fixture = arg[i]
  local orig = slurp(fixture)
  local tabs = tables(orig)
  local count = {}
  for _, c in ipairs(classes) do count[c] = 0 end
  for _, c in ipairs(extras) do count[c] = 0 end
  for round = 0, rounds - 1 do
    sh(table.concat({ quote(cr), "corrupt", profile, "--master", master, "--round", tostring(round), "-o", quote(tmp), quote(fixture), "2>/dev/null" }, " "))
    local d = slurp(tmp)
    -- every changed byte (a swap changes two); `changed` is the first
    local changed, is_changed = nil, {}
    for k = 1, math.min(#d, #orig) do
      if d:byte(k) ~= orig:byte(k) then
        is_changed[k - 1] = true
        changed = changed or k - 1
      end
    end
    local hit
    for _, t in ipairs(tabs) do if changed and changed >= t.first and changed <= t.last then hit = t end end
    local report = sh(quote(jpegz) .. " " .. quote(tmp) .. " 2>&1")
    local class
    -- The first line is "PATH: VERDICT ...".
    local verdict = report:match("^[^\n]*: (%a[%w_]*)")
    if verdict == "valid" or verdict == "known_defect" then
      class = "accepted"
    else
      -- The stop form, or the scan-end form (validate, 2026-11-29).
      local stop = report:match("decoding stopped[^\n]*") or report:match("%d+ of the scan.s %d+ restart intervals that end in an RST did not decode correctly[^\n]*")
      if not stop then
        class = "no-stop"
      else
        local cls, id = stop:match("canonical Huffman table (%u%u) (%d)")
        local name = hit and ((hit.class == 0 and "DC" or "AC") .. " " .. hit.id)
        if stop:match("which one not determined") then
          -- several tables listed: is the damaged one among them?
          cls, id = nil, nil
          for c, n in stop:gmatch("in (%u%u) (%d) %(bytes") do
            if name == c .. " " .. n then cls, id = c, n end
          end
        end
        local byte = tonumber(stop:match("reading byte (%d+)"))
        local b1, b2 = stop:match("swapping bytes (%d+) and (%d+)")
        if cls and name == cls .. " " .. id and stop:match("which one not determined") then
          class = "ambiguous"
        elseif cls and name == cls .. " " .. id then
          -- exact: every byte the repair names is one the profile changed
          local named = byte and { byte } or { tonumber(b1), tonumber(b2) }
          local all = #named > 0
          for _, n in ipairs(named) do all = all and is_changed[n] == true end
          class = all and "exact" or "table"
          if class == "exact" and not stop:match("^decoding stopped") then
            -- NAMING_SCANEND_LOG=1: the failed-interval count of each exact
            -- scan-end name, on stderr ("SCAN_END_EXACT N").
            if os.getenv("NAMING_SCANEND_LOG") == "1" then
              local u = not stop:match(" or 0x") and not stop:match("fits? as many") and not stop:match("not determined")
              io.stderr:write(("SCAN_END_EXACT %s unique=%d %s r%d %s\n"):format(stop:match("^(%d+) of the scan.s %d+ restart intervals") or "?", u and 1 or 0,
                fixture:match("([^/]+)%.jpg$"), round, stop:match("swapping bytes [^;]*") or stop:match("reading byte [^;]*") or "?"))
            end
            count.scan_end_exact = count.scan_end_exact + 1
            total.scan_end_exact = total.scan_end_exact + 1
            local fit, of = stop:match("with it, (%d+) of the scan.s (%d+)")
            local unique = not stop:match(" or 0x") and not stop:match("fits? as many")
            if fit and fit == of and unique then
              count.scan_end_exact_full_unique = count.scan_end_exact_full_unique + 1
              total.scan_end_exact_full_unique = total.scan_end_exact_full_unique + 1
            end
          end
        else
          class = "other"
        end
      end
    end
    if verbose and (class == "table" or class == "other" or class == "ambiguous") then
      io.stderr:write(("%s round %d: %s; changed %s in %s\n  %s\n"):format(fixture, round, class, changed or "none",
        hit and ((hit.class == 0 and "DC" or "AC") .. " " .. hit.id) or "no table", report:match("decoding stopped[^\n]*") or ""))
    end
    count[class] = count[class] + 1
    total[class] = total[class] + 1
  end
  local row = { fixture, tostring(rounds) }
  for _, c in ipairs(classes) do row[#row + 1] = tostring(count[c]) end
  for _, c in ipairs(extras) do row[#row + 1] = tostring(count[c]) end
  print(table.concat(row, "\t"))
end
local row = { "(all)", "" }
for _, c in ipairs(classes) do row[#row + 1] = tostring(total[c]) end
for _, c in ipairs(extras) do row[#row + 1] = tostring(total[c]) end
print(table.concat(row, "\t"))
os.remove(tmp)
