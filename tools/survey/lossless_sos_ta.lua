-- lossless_sos_ta.lua FILE...
--
-- Producer check for finding 75 on lossless scans (validate, 2026-11-29):
-- counts the SOS Td/Ta selector values of every lossless (SOF3) stream
-- embedded anywhere in FILE (DNG and CR2 tiles, DICOM fragments, plain
-- .jpg). A stream is recognized by structure, not by a stray FF C3: an
-- SOF3 whose length is 8 + 3*Nf with 2 <= P <= 16 and 1 <= Nf <= 4, then
-- the next SOS whose length is 6 + 2*Ns with Ns <= Nf and every component
-- one the SOF3 declares. Prints, per file, the streams found and the
-- histogram of Ta values, then the totals. LuaJIT, no dependencies.

local total_streams, total_scans, ta_hist = 0, 0, {}
local function u16(d, i) return d:byte(i) * 256 + d:byte(i + 1) end

for a = 1, #arg do
  local f = io.open(arg[a], "rb")
  if f then
    local d = f:read("a"); f:close()
    local streams, scans, hist = 0, 0, {}
    local i = 1
    while true do
      local p = d:find("\255\195", i, true)
      if not p or p + 9 > #d then break end
      i = p + 2
      local len, prec, nf = u16(d, p + 2), d:byte(p + 4), d:byte(p + 9)
      if nf >= 1 and nf <= 4 and len == 8 + 3 * nf and prec >= 2 and prec <= 16 and p + 1 + len <= #d then
        local ids = {}
        for c = 0, nf - 1 do ids[d:byte(p + 10 + 3 * c)] = true end
        local s = d:find("\255\218", p + 2 + len, true)
        if s and s + 4 <= #d then
          local slen, ns = u16(d, s + 2), d:byte(s + 4)
          local ok = ns >= 1 and ns <= nf and slen == 6 + 2 * ns and s + 1 + slen <= #d
          if ok then for c = 0, ns - 1 do ok = ok and ids[d:byte(s + 5 + 2 * c)] == true end end
          if ok then
            streams = streams + 1
            scans = scans + 1
            for c = 0, ns - 1 do
              local ta = d:byte(s + 6 + 2 * c) % 16
              hist[ta] = (hist[ta] or 0) + 1
              ta_hist[ta] = (ta_hist[ta] or 0) + 1
            end
            i = s + 2 + slen
          end
        end
      end
    end
    if streams > 0 then
      local parts = {}
      for ta, n in pairs(hist) do parts[#parts + 1] = ("Ta=%d: %d"):format(ta, n) end
      table.sort(parts)
      print(("%s\t%d streams\t%s"):format(arg[a], streams, table.concat(parts, ", ")))
    end
    total_streams = total_streams + streams
    total_scans = total_scans + scans
  end
end
local parts = {}
for ta, n in pairs(ta_hist) do parts[#parts + 1] = ("Ta=%d: %d"):format(ta, n) end
table.sort(parts)
print(("(all)\t%d streams in %d files\t%s"):format(total_streams, #arg, table.concat(parts, ", ")))
