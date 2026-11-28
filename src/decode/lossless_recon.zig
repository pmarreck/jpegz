//! Streaming lossless sample reconstruction (T.81 H.1.2) for validation.
//! The SOF3 codec check walks a scan without producing pixels; this adds
//! the reconstruction, keeping for each component only its current MCU
//! row's sample rows and the row above, so memory follows the width. It
//! counts samples that reconstruct above 2^P - 1 (finding 78).

const std = @import("std");
const Allocator = std.mem.Allocator;
const predict = @import("lossless_frame.zig").predict;
const FindingsSink = @import("findings.zig").FindingsSink;

/// One scan component: its identifier and the samples it codes per MCU.
pub const Comp = struct { id: u8, h: usize, v: usize };

const Plane = struct {
    id: u8,
    h: usize,
    v: usize,
    /// Samples per row in the MCU-padded grid (MCU columns * h).
    stride: usize,
    /// The component's extent within the image (T.81 A.1.1); padding
    /// samples beyond it are reconstructed but never judged.
    width: usize,
    height: usize,
    /// Row 0 is the last sample row of the previous MCU row; rows 1..v are
    /// the current MCU row's.
    rows: []u16,
};

/// Samples above the precision in one scan: how many, and the first.
pub const OutOfRange = struct {
    count: usize = 0,
    id: u8 = 0,
    value: u16 = 0,
    offset: u64 = 0,

    /// Count one; the first also records where it is.
    pub fn note(self: *OutOfRange, id: u8, value: u16, offset: u64) void {
        if (self.count == 0) self.* = .{ .id = id, .value = value, .offset = offset };
        self.count += 1;
    }

    /// Finding 78 (validate, 2026-11-28): WARN once per scan, exact at the
    /// MCU holding the first such sample. `value` is the reconstruction,
    /// before any point transform.
    pub fn report(self: *const OutOfRange, sink: *FindingsSink, precision: u8, pt: u4) Allocator.Error!void {
        if (self.count == 0) return;
        const bits = precision - pt;
        const max = (@as(u32, 1) << @intCast(bits)) - 1;
        var buf: [192]u8 = undefined;
        const detail = (if (pt == 0)
            std.fmt.bufPrint(&buf, "component {d} reconstructs to {d}, above 2^{d}-1 = {d} (T.81 H.1.2); {d} sample(s) in this scan exceed it", .{ self.id, self.value, bits, max, self.count })
        else
            std.fmt.bufPrint(&buf, "component {d} reconstructs to {d} before the point transform (Pt={d}), above 2^{d}-1 = {d} (T.81 H.1.2); {d} sample(s) in this scan exceed it", .{ self.id, self.value, pt, bits, max, self.count })) catch buf[0..0];
        try sink.emitExact(.warn, .lossless_sample_out_of_range, self.offset, detail);
    }
};

pub const Recon = struct {
    allocator: Allocator,
    planes: [4]Plane = undefined,
    n: usize = 0,
    selector: u8,
    initial: i32,
    /// Largest sample in range, before the point transform.
    max: u32,
    /// MCU row where the current restart interval began.
    first_mcu_row: usize = 0,
    out_of_range: OutOfRange = .{},

    /// `comps` lists the scan's components in scan order; `columns` counts
    /// MCUs per row. `max_h` and `max_v` are the frame's largest sampling
    /// factors (1 for a non-interleaved scan, whose MCU is one sample).
    pub fn init(allocator: Allocator, frame_w: usize, frame_h: usize, max_h: usize, max_v: usize, columns: usize, comps: []const Comp, selector: u8, precision: u8, pt: u4) Allocator.Error!Recon {
        var r = Recon{
            .allocator = allocator,
            .selector = selector,
            .initial = @as(i32, 1) << @intCast(precision - pt - 1),
            .max = (@as(u32, 1) << @intCast(precision - pt)) - 1,
        };
        errdefer r.deinit();
        for (comps) |c| {
            const stride = columns * c.h;
            const rows = try allocator.alloc(u16, (c.v + 1) * stride);
            @memset(rows, 0);
            r.planes[r.n] = .{
                .id = c.id,
                .h = c.h,
                .v = c.v,
                .stride = stride,
                .width = std.math.divCeil(usize, frame_w * c.h, max_h) catch unreachable,
                .height = std.math.divCeil(usize, frame_h * c.v, max_v) catch unreachable,
                .rows = rows,
            };
            r.n += 1;
        }
        return r;
    }

    pub fn deinit(self: *Recon) void {
        for (self.planes[0..self.n]) |p| self.allocator.free(p.rows);
        self.n = 0;
    }

    /// A restart before MCU row `mcu_row` (lossless restarts span whole
    /// MCU rows, T.81 H.1.1).
    pub fn restart(self: *Recon, mcu_row: usize) void {
        self.first_mcu_row = mcu_row;
    }

    /// Reconstruct sample `k` (raster order within the MCU) of scan
    /// component `ci` in the MCU at (`mcu_col`, `mcu_row`) from difference
    /// `diff`. Returns the sample when it lies in the image and above the
    /// precision.
    pub fn sample(self: *Recon, ci: usize, k: usize, mcu_col: usize, mcu_row: usize, diff: i32) ?u16 {
        const p = &self.planes[ci];
        const dy = k / p.h;
        const x = mcu_col * p.h + k % p.h;
        const cur = p.rows[(1 + dy) * p.stride ..][0..p.stride];
        const above = p.rows[dy * p.stride ..][0..p.stride];
        // H.1.2.1: the first sample row of the image and of each restart
        // interval predicts from the left (the initial value at its start);
        // the first column of the other rows from above.
        const first_row = mcu_row == self.first_mcu_row and dy == 0;
        const pred: i32 = if (first_row and x == 0)
            self.initial
        else if (first_row)
            cur[x - 1]
        else if (x == 0)
            above[0]
        else
            predict(self.selector, cur[x - 1], above[x], above[x - 1]);
        const value: u16 = @intCast((pred + diff) & 0xFFFF);
        cur[x] = value;
        const judged = x < p.width and mcu_row * p.v + dy < p.height;
        return if (judged and value > self.max) value else null;
    }

    /// After the last MCU of an MCU row: its last sample row becomes the
    /// row above the next one.
    pub fn endMcuRow(self: *Recon) void {
        for (self.planes[0..self.n]) |p| @memcpy(p.rows[0..p.stride], p.rows[p.v * p.stride ..][0..p.stride]);
    }
};
