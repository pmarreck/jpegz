-- entropy_false_attribution.lua JPEGZ ROUNDS SEED BURST INTERVALS FIXTURE...
--
-- The false-attribution control validate asked for (2026-11-29) before the
-- scan-end table-damage finding ships. Every case damages entropy-coded data
-- only (the Huffman tables stay intact): BURST bytes (1 or 2) in each of
-- INTERVALS (2 or more) different restart intervals of one scan, each changed to another value
-- that is not 0xFF, never right after an 0xFF. Any table-damage repair
-- finding jpegz then reports names a table that was never damaged: a false
-- attribution.
--
-- Prints, per fixture: cases, rejected, accepted, and the repair findings
-- (stop form and scan-end form). NAMING_VERBOSE=1 prints each false
-- attribution on stderr; NAMING_SAVE_DIR=DIR also copies each such case to
-- DIR/<fixture name>-r<round>.jpg. Deterministic for a SEED. LuaJIT, no
-- dependencies.

local jpegz, rounds, seed, burst, nint = arg[1], tonumber(arg[2]), tonumber(arg[3]), tonumber(arg[4]), tonumber(arg[5])
assert(jpegz and rounds and seed and burst and nint and nint >= 2 and arg[6], "usage: entropy_false_attribution.lua JPEGZ ROUNDS SEED BURST INTERVALS FIXTURE...")
local verbose = os.getenv("NAMING_VERBOSE") == "1"
local tmp = os.getenv("NAMING_CASE") or "entropy_false_attribution_case.jpg"

local state = seed
local function rand(n) -- 0 <= r < n, from a 31-bit LCG
  state = (1103515245 * state + 12345) % 2147483648
  return math.floor(state / 65536) % n
end

local function slurp(path)
  local f = assert(io.open(path, "rb")); local s = f:read("a"); f:close(); return s
end
local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- Each scan's restart intervals: { {first, last}, ... } of 1-based byte
-- positions, found by walking segments by length from SOI.
local function scans(d)
  local out, pos = {}, 3
  while pos + 3 <= #d do
    if d:byte(pos) ~= 0xFF then break end
    local m = d:byte(pos + 1)
    if m == 0xD9 then break end
    if m == 0xD8 or m == 0x01 or (m >= 0xD0 and m <= 0xD7) then
      pos = pos + 2
    else
      local len = d:byte(pos + 2) * 256 + d:byte(pos + 3)
      pos = pos + 2 + len
      if m == 0xDA then
        local intervals, first = {}, pos
        while pos < #d do
          local b, c = d:byte(pos), d:byte(pos + 1)
          if b == 0xFF and c ~= 0 then
            if c >= 0xD0 and c <= 0xD7 then
              intervals[#intervals + 1] = { first, pos - 1 }
              pos = pos + 2
              first = pos
            else
              intervals[#intervals + 1] = { first, pos - 1 }
              break
            end
          else
            pos = pos + 1
          end
        end
        out[#out + 1] = intervals
      end
    end
  end
  return out
end

local function damageable(d, p)
  return d:byte(p) ~= 0xFF and (p == 1 or d:byte(p - 1) ~= 0xFF)
end

print("fixture\tcases\trejected\taccepted\trepair_stop\trepair_scan_end\tfull_fit\tfull_fit_unique")
local totals = { 0, 0, 0, 0, 0, 0, 0 }
for i = 6, #arg do
  local fixture = arg[i]
  local orig = slurp(fixture)
  local eligible = {}
  for _, iv in ipairs(scans(orig)) do if #iv >= nint + 1 then eligible[#eligible + 1] = iv end end
  assert(#eligible > 0, fixture .. ": no scan with enough intervals")
  local counts = { 0, 0, 0, 0, 0, 0, 0 }
  for round = 1, rounds do
    local iv = eligible[rand(#eligible) + 1]
    -- nint distinct intervals of that scan
    local chosen, picked = {}, {}
    while #picked < nint do
      local k = rand(#iv) + 1
      if not chosen[k] then chosen[k] = true; picked[#picked + 1] = k end
    end
    local bytes = {}
    for k = 1, #orig do bytes[k] = orig:byte(k) end
    for _, k in ipairs(picked) do
      local lo, hi = iv[k][1], iv[k][2]
      local p = lo + rand(math.max(hi - lo + 1, 1))
      for j = 0, burst - 1 do
        local q = math.min(p + j, hi)
        if damageable(orig, q) then
          local v = bytes[q]
          repeat v = bit.bxor(bytes[q], rand(255) + 1) until v ~= 0xFF
          bytes[q] = v
        end
      end
    end
    local o = assert(io.open(tmp, "wb"))
    for k = 1, #bytes, 4096 do o:write(string.char(unpack(bytes, k, math.min(k + 4095, #bytes)))) end
    o:close()
    local p = assert(io.popen(quote(jpegz) .. " " .. quote(tmp) .. " 2>&1")); local report = p:read("a"); p:close()
    counts[1] = counts[1] + 1
    local verdict = report:match("^[^\n]*: (%a[%w_]*)")
    if verdict == "valid" or verdict == "known_defect" then counts[3] = counts[3] + 1 else counts[2] = counts[2] + 1 end
    local stop = report:match("decoding stopped: [^\n]*canonical Huffman table[^\n]*")
    local scan_end = report:match("%d+ of the scan.s %d+ restart intervals that end in an RST did not decode correctly[^\n]*")
    if stop then counts[4] = counts[4] + 1 end
    if scan_end then
      counts[5] = counts[5] + 1
      -- Candidate tightenings: every interval decodes with the edit, and
      -- the edit is unique (one value, no rival that fits as many).
      local fit, of = scan_end:match("with it, (%d+) of the scan.s (%d+)")
      if not fit then fit, of = scan_end:match("and (%d+) of the scan.s (%d+) intervals") end
      local full = fit ~= nil and fit == of
      local unique = not scan_end:match(" or 0x") and not scan_end:match("fits? as many") and not scan_end:match("not determined")
      if full then counts[6] = counts[6] + 1 end
      if full and unique then counts[7] = counts[7] + 1 end
    end
    -- NAMING_SCANEND_LOG=1: each scan-end name's failed-interval count and
    -- whether its edit is unique, on stderr ("SCAN_END N unique=0|1").
    if scan_end and os.getenv("NAMING_SCANEND_LOG") == "1" then
      local u = not scan_end:match(" or 0x") and not scan_end:match("fits? as many") and not scan_end:match("not determined")
      io.stderr:write(("SCAN_END %s unique=%d\n"):format(scan_end:match("^(%d+)"), u and 1 or 0))
    end
    local save_dir = os.getenv("NAMING_SAVE_DIR")
    if save_dir and (stop or scan_end) then
      local out = assert(io.open(("%s/%s-r%d.jpg"):format(save_dir, fixture:match("([^/]+)%.jpg$"), round), "wb"))
      out:write(slurp(tmp)); out:close()
    end
    if verbose and (stop or scan_end) then
      io.stderr:write(("%s round %d (intervals %s): %s\n"):format(fixture, round, table.concat(picked, ","), stop or scan_end))
    end
  end
  local row = { fixture }
  for k = 1, 7 do row[#row + 1] = tostring(counts[k]); totals[k] = totals[k] + counts[k] end
  print(table.concat(row, "\t"))
end
local row = { "(all)" }
for k = 1, 7 do row[#row + 1] = tostring(totals[k]) end
print(table.concat(row, "\t"))
os.remove(tmp)
