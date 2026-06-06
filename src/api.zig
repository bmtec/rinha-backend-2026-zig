const std = @import("std");

const DIMS = 16;
const REAL_DIMS = 14;
const KNN_K = 5;
const MAX_MERCHANTS = 16;
const SCALE_F: f32 = 10000.0;
const MAX_AMOUNT: f32 = 10000.0;
const MAX_INSTALLMENTS: f32 = 12.0;
const AMOUNT_VS_AVG_RATIO: f32 = 10.0;
const MAX_MINUTES: f32 = 1440.0;
const MAX_KM: f32 = 1000.0;
const MAX_TX_COUNT_24H: f32 = 20.0;
const MAX_MERCHANT_AVG_AMOUNT: f32 = 10000.0;

const MAGIC_RINH: u32 = 0x52494E48;
const INDEX_VERSION: u32 = 5;
const MIN_SUPPORTED_VERSION: u32 = 3;
const HEADER_BYTES: usize = 20;
const SECTION_ALIGN: usize = 32;
const BLOCK_SIZE: usize = 128;
const MAX_NPROBE: usize = 128;
const MAX_CENTROIDS: usize = 2048;
const SCAN_CHUNK: usize = BLOCK_SIZE;
const K_RERANK: usize = 5;

const MAX_EVENTS = 1024;
const READ_CHUNK = 4096;
const MAX_FD_SLOTS = 65536;
const CONN_BUF_CAP = 16 * 1024;
const POOL_CAP = 512;
const LISTEN_TOKEN = std.math.maxInt(u64);
const EPOLLIN: u32 = 0x001;

const Vec = [DIMS]i16;

const Cell = extern struct {
    start: u32,
    count: u32,
    block_start: u32,
    block_count: u32,
};

const Bounds = extern struct {
    min: Vec,
    max: Vec,
};

const ZigEvent = extern struct {
    events: u32,
    data: u64,
};

const RecvFdResult = extern struct {
    kind: c_int,
    fd: c_int,
};

extern fn zig_getenv(key: [*:0]const u8) ?[*:0]const u8;
extern fn zig_env_int(key: [*:0]const u8, def: c_int) c_int;
extern fn zig_ignore_sigpipe() void;
extern fn zig_close_fd(fd: c_int) void;
extern fn zig_set_nonblocking(fd: c_int) void;
extern fn zig_set_tcp_nodelay(fd: c_int) void;
extern fn zig_set_quickack(fd: c_int) void;
extern fn zig_uds_listener(path: [*:0]const u8, backlog: c_int, seqpacket: c_int) c_int;
extern fn zig_accept_nb(fd: c_int) c_int;
extern fn zig_read_nb(fd: c_int, buf: [*]u8, len: usize) isize;
extern fn zig_write_all_nb(fd: c_int, buf: [*]const u8, len: usize) c_int;
extern fn zig_recv_fd_nb(channel: c_int) RecvFdResult;
extern fn zig_epoll_create() c_int;
extern fn zig_epoll_add(epfd: c_int, fd: c_int, events: u32, data: u64) c_int;
extern fn zig_epoll_del(epfd: c_int, fd: c_int) c_int;
extern fn zig_epoll_wait_us(epfd: c_int, out: [*]ZigEvent, maxevents: c_int, timeout_us: c_int) c_int;
extern fn zig_open_ro(path: [*:0]const u8) c_int;
extern fn zig_file_size(fd: c_int) isize;
extern fn zig_mmap_ro(fd: c_int, len: usize) ?*anyopaque;
extern fn zig_madvise_mlock(addr: *const anyopaque, len: usize) void;

extern fn distances_to_slice_i16(query: *const Vec, vectors: [*]const Vec, len: usize, out: [*]i64) void;
extern fn lower_bound_block_i16(q: *const Vec, block: *const Bounds) i64;

const Slice = []const u8;

const Payload = struct {
    amount: f32 = 0,
    installments: u32 = 0,
    requested_at: [20]u8 = [_]u8{0} ** 20,
    avg_amount: f32 = 0,
    tx_count_24h: u32 = 0,
    known_merchants: [MAX_MERCHANTS]Slice = undefined,
    known_merchants_len: usize = 0,
    merchant_id: Slice = &[_]u8{},
    mcc: [4]u8 = [_]u8{0} ** 4,
    merchant_avg_amount: f32 = 0,
    is_online: bool = false,
    card_present: bool = false,
    km_from_home: f32 = 0,
    has_last_transaction: bool = false,
    last_tx_timestamp: [20]u8 = [_]u8{0} ** 20,
    has_last_ts: bool = false,
    km_from_current: f32 = 0,
    has_km_current: bool = false,
};

const Pair = struct {
    dist: i64,
    idx: u32,
};

const Top = struct {
    dist: f32,
    label: u8,
};

const QueryOptions = struct {
    nprobe: usize,
    repair_probe: usize,
    repair_min: u8,
    repair_max: u8,
};

const Index = struct {
    num_vectors: usize,
    num_centroids: usize,
    centroids: []const Vec,
    cells: []const Cell,
    cell_bounds: ?[]const Bounds,
    blocks: []const Bounds,
    vectors: []const Vec,
    labels: []const u8,
    blocks_len: usize,
};

const Conn = struct {
    buf: [CONN_BUF_CAP]u8 = undefined,
    len: usize = 0,
};

var conn_slots = [_]?*Conn{null} ** MAX_FD_SLOTS;
var conn_pool_storage: [POOL_CAP]Conn = undefined;
var conn_pool: [POOL_CAP]*Conn = undefined;
var conn_pool_len: usize = 0;

fn alignUp(off: usize, alignment: usize) usize {
    return (off + alignment - 1) & ~(alignment - 1);
}

fn readU32(b: []const u8, off: usize) u32 {
    return @as(u32, b[off]) |
        (@as(u32, b[off + 1]) << 8) |
        (@as(u32, b[off + 2]) << 16) |
        (@as(u32, b[off + 3]) << 24);
}

fn ptrSlice(comptime T: type, data: []const u8, off: usize, len: usize) []const T {
    const p: [*]const T = @ptrCast(@alignCast(data.ptr + off));
    return p[0..len];
}

fn indexFromBytes(data: []const u8) ?Index {
    if (data.len < HEADER_BYTES) return null;
    const magic = readU32(data, 0);
    const version = readU32(data, 4);
    const num_vectors: usize = readU32(data, 8);
    const num_centroids: usize = readU32(data, 12);
    const dims = readU32(data, 16);
    if (magic != MAGIC_RINH or version < MIN_SUPPORTED_VERSION or version > INDEX_VERSION or dims != DIMS) return null;

    const aligned = version >= 4;
    const centroids_bytes = num_centroids * DIMS * @sizeOf(i16);
    const cells_bytes = num_centroids * @sizeOf(Cell);
    const vectors_bytes = num_vectors * DIMS * @sizeOf(i16);
    const labels_bytes = num_vectors;

    const centroids_off = if (aligned) alignUp(HEADER_BYTES, SECTION_ALIGN) else HEADER_BYTES;
    const cells_off = centroids_off + centroids_bytes;
    const cells_end = cells_off + cells_bytes;
    if (cells_end > data.len) return null;

    const cells = ptrSlice(Cell, data, cells_off, num_centroids);
    var num_blocks: usize = 0;
    for (cells) |cell| {
        const start: usize = cell.start;
        const count: usize = cell.count;
        if (start + count > num_vectors) return null;
        const end: usize = @as(usize, cell.block_start) + @as(usize, cell.block_count);
        if (end > num_blocks) num_blocks = end;
    }

    var cell_bounds: ?[]const Bounds = null;
    var blocks_base_off = cells_end;
    if (version >= 5) {
        const cell_bounds_off = if (aligned) alignUp(cells_end, SECTION_ALIGN) else cells_end;
        const cell_bounds_end = cell_bounds_off + num_centroids * @sizeOf(Bounds);
        if (cell_bounds_end > data.len) return null;
        cell_bounds = ptrSlice(Bounds, data, cell_bounds_off, num_centroids);
        blocks_base_off = cell_bounds_end;
    }

    const blocks_off = if (aligned) alignUp(blocks_base_off, SECTION_ALIGN) else blocks_base_off;
    const blocks_bytes = num_blocks * @sizeOf(Bounds);
    const vectors_off = if (aligned) alignUp(blocks_off + blocks_bytes, SECTION_ALIGN) else blocks_off + blocks_bytes;
    const labels_off = vectors_off + vectors_bytes;
    if (labels_off + labels_bytes > data.len) return null;

    return Index{
        .num_vectors = num_vectors,
        .num_centroids = num_centroids,
        .centroids = ptrSlice(Vec, data, centroids_off, num_centroids),
        .cells = cells,
        .cell_bounds = cell_bounds,
        .blocks = ptrSlice(Bounds, data, blocks_off, num_blocks),
        .vectors = ptrSlice(Vec, data, vectors_off, num_vectors),
        .labels = data[labels_off .. labels_off + labels_bytes],
        .blocks_len = num_blocks,
    };
}

fn skipWs(b: []const u8, start: usize) usize {
    var i = start;
    while (i < b.len) : (i += 1) {
        switch (b[i]) {
            ' ', '\t', '\n', '\r' => {},
            else => break,
        }
    }
    return i;
}

fn findValue(b: []const u8, base: usize, key: []const u8) ?usize {
    if (base >= b.len) return null;
    if (std.mem.indexOfPos(u8, b, base, key)) |p| return p + key.len;
    return null;
}

fn parseF32At(b: []const u8, start: usize) ?f32 {
    var i = skipWs(b, start);
    var neg = false;
    if (i < b.len and b[i] == '-') {
        neg = true;
        i += 1;
    }
    var int_part: f32 = 0;
    var saw = false;
    while (i < b.len and b[i] >= '0' and b[i] <= '9') : (i += 1) {
        int_part = int_part * 10.0 + @as(f32, @floatFromInt(b[i] - '0'));
        saw = true;
    }
    var value = int_part;
    if (i < b.len and b[i] == '.') {
        i += 1;
        var frac: f32 = 0;
        var scale: f32 = 1;
        while (i < b.len and b[i] >= '0' and b[i] <= '9') : (i += 1) {
            frac = frac * 10.0 + @as(f32, @floatFromInt(b[i] - '0'));
            scale *= 10.0;
            saw = true;
        }
        value += frac / scale;
    }
    if (!saw) return null;
    return if (neg) -value else value;
}

fn parseU32At(b: []const u8, start: usize) ?u32 {
    var i = skipWs(b, start);
    var value: u32 = 0;
    var saw = false;
    while (i < b.len and b[i] >= '0' and b[i] <= '9') : (i += 1) {
        value = value * 10 + @as(u32, b[i] - '0');
        saw = true;
    }
    return if (saw) value else null;
}

fn parseBoolAt(b: []const u8, start: usize) ?bool {
    const i = skipWs(b, start);
    if (i + 4 <= b.len and std.mem.eql(u8, b[i .. i + 4], "true")) return true;
    if (i + 5 <= b.len and std.mem.eql(u8, b[i .. i + 5], "false")) return false;
    return null;
}

const ParsedString = struct {
    value: []const u8,
    next: usize,
};

fn parseStringAt(b: []const u8, start: usize) ?ParsedString {
    const i = skipWs(b, start);
    if (i >= b.len or b[i] != '"') return null;
    const begin = i + 1;
    const rest = b[begin..];
    const rel = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    const end = begin + rel;
    return ParsedString{ .value = b[begin..end], .next = end + 1 };
}

fn copyFixed(src: []const u8, dest: []u8) bool {
    if (src.len < dest.len) return false;
    @memcpy(dest, src[0..dest.len]);
    return true;
}

fn parseStringArray(b: []const u8, start: usize, out: *Payload) bool {
    var i = skipWs(b, start);
    if (i >= b.len or b[i] != '[') return false;
    i += 1;
    out.known_merchants_len = 0;
    while (true) {
        i = skipWs(b, i);
        if (i >= b.len) return false;
        if (b[i] == ']') return true;
        if (b[i] == ',') {
            i += 1;
            continue;
        }
        const ps = parseStringAt(b, i) orelse return false;
        if (out.known_merchants_len < MAX_MERCHANTS) {
            out.known_merchants[out.known_merchants_len] = ps.value;
            out.known_merchants_len += 1;
        }
        i = ps.next;
    }
}

fn parsePayload(buf: []const u8) ?Payload {
    var out = Payload{};
    const tx = std.mem.indexOf(u8, buf, "\"transaction\":") orelse return null;
    const cust = std.mem.indexOf(u8, buf, "\"customer\":") orelse return null;
    const merch = std.mem.indexOf(u8, buf, "\"merchant\":") orelse return null;
    const term = std.mem.indexOf(u8, buf, "\"terminal\":") orelse return null;
    const last = std.mem.indexOf(u8, buf, "\"last_transaction\":") orelse return null;

    out.amount = parseF32At(buf, findValue(buf, tx, "\"amount\":") orelse return null) orelse return null;
    out.installments = parseU32At(buf, findValue(buf, tx, "\"installments\":") orelse return null) orelse return null;
    const requested = parseStringAt(buf, findValue(buf, tx, "\"requested_at\":") orelse return null) orelse return null;
    if (!copyFixed(requested.value, out.requested_at[0..])) return null;

    out.avg_amount = parseF32At(buf, findValue(buf, cust, "\"avg_amount\":") orelse return null) orelse return null;
    out.tx_count_24h = parseU32At(buf, findValue(buf, cust, "\"tx_count_24h\":") orelse return null) orelse return null;
    if (!parseStringArray(buf, findValue(buf, cust, "\"known_merchants\":") orelse return null, &out)) return null;

    const merchant_id = parseStringAt(buf, findValue(buf, merch, "\"id\":") orelse return null) orelse return null;
    out.merchant_id = merchant_id.value;
    const mcc = parseStringAt(buf, findValue(buf, merch, "\"mcc\":") orelse return null) orelse return null;
    if (!copyFixed(mcc.value, out.mcc[0..])) return null;
    out.merchant_avg_amount = parseF32At(buf, findValue(buf, merch, "\"avg_amount\":") orelse return null) orelse return null;

    out.is_online = parseBoolAt(buf, findValue(buf, term, "\"is_online\":") orelse return null) orelse return null;
    out.card_present = parseBoolAt(buf, findValue(buf, term, "\"card_present\":") orelse return null) orelse return null;
    out.km_from_home = parseF32At(buf, findValue(buf, term, "\"km_from_home\":") orelse return null) orelse return null;

    const last_val = skipWs(buf, last + 19);
    if (last_val + 4 <= buf.len and std.mem.eql(u8, buf[last_val .. last_val + 4], "null")) {
        out.has_last_transaction = false;
        return out;
    }

    out.has_last_transaction = true;
    const last_ts = parseStringAt(buf, findValue(buf, last, "\"timestamp\":") orelse return null) orelse return null;
    if (!copyFixed(last_ts.value, out.last_tx_timestamp[0..])) return null;
    out.has_last_ts = true;
    out.km_from_current = parseF32At(buf, findValue(buf, last, "\"km_from_current\":") orelse return null) orelse return null;
    out.has_km_current = true;
    return out;
}

fn clamp01(x: f32) f32 {
    if (x < 0) return 0;
    if (x > 1) return 1;
    return x;
}

fn d2(b: *const [20]u8, i: usize) i32 {
    return @as(i32, b[i] - '0') * 10 + @as(i32, b[i + 1] - '0');
}

fn d4(b: *const [20]u8, i: usize) i32 {
    return @as(i32, b[i] - '0') * 1000 + @as(i32, b[i + 1] - '0') * 100 + @as(i32, b[i + 2] - '0') * 10 + @as(i32, b[i + 3] - '0');
}

const ParsedTs = struct {
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
};

fn parseTs(ts: *const [20]u8) ParsedTs {
    return ParsedTs{
        .year = d4(ts, 0),
        .month = d2(ts, 5),
        .day = d2(ts, 8),
        .hour = d2(ts, 11),
        .minute = d2(ts, 14),
    };
}

fn sakamoto(y0: i32, m: i32, d: i32) i32 {
    const t = [_]i32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    var y = y0;
    if (m < 3) y -= 1;
    const r = @mod(y + @divTrunc(y, 4) - @divTrunc(y, 100) + @divTrunc(y, 400) + t[@as(usize, @intCast(m - 1))] + d, 7);
    return r;
}

fn weekdayMon0(p: ParsedTs) i32 {
    return @mod(sakamoto(p.year, p.month, p.day) + 6, 7);
}

fn daysFromCivil(y0: i32, m0: i32, d0: i32) i64 {
    var y: i64 = y0;
    const m: i64 = m0;
    const d: i64 = d0;
    if (m <= 2) y -= 1;
    const era: i64 = if (y >= 0) @divTrunc(y, 400) else @divTrunc(y - 399, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const mm: u64 = @intCast(if (m > 2) m - 3 else m + 9);
    const doy: u64 = (153 * mm + 2) / 5 + @as(u64, @intCast(d)) - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

fn minuteOfDay(p: ParsedTs) i64 {
    return @as(i64, p.hour) * 60 + p.minute;
}

fn totalMinutes(p: ParsedTs) i64 {
    return daysFromCivil(p.year, p.month, p.day) * 1440 + minuteOfDay(p);
}

fn minutesDiff(current: ParsedTs, last: ParsedTs) i64 {
    if (current.year == last.year and current.month == last.month and current.day == last.day) {
        return minuteOfDay(current) - minuteOfDay(last);
    }
    return totalMinutes(current) - totalMinutes(last);
}

fn isUnknownMerchant(p: *const Payload) bool {
    var i: usize = 0;
    while (i < p.known_merchants_len) : (i += 1) {
        if (std.mem.eql(u8, p.known_merchants[i], p.merchant_id)) return false;
    }
    return true;
}

fn mccRisk(mcc: *const [4]u8) f32 {
    const x: u32 = (@as(u32, mcc[0]) << 24) | (@as(u32, mcc[1]) << 16) | (@as(u32, mcc[2]) << 8) | @as(u32, mcc[3]);
    return switch (x) {
        (@as(u32, '5') << 24) | (@as(u32, '4') << 16) | (@as(u32, '1') << 8) | @as(u32, '1') => 0.15,
        (@as(u32, '5') << 24) | (@as(u32, '8') << 16) | (@as(u32, '1') << 8) | @as(u32, '2') => 0.30,
        (@as(u32, '5') << 24) | (@as(u32, '9') << 16) | (@as(u32, '1') << 8) | @as(u32, '2') => 0.20,
        (@as(u32, '5') << 24) | (@as(u32, '9') << 16) | (@as(u32, '4') << 8) | @as(u32, '4') => 0.45,
        (@as(u32, '7') << 24) | (@as(u32, '8') << 16) | (@as(u32, '0') << 8) | @as(u32, '1') => 0.80,
        (@as(u32, '7') << 24) | (@as(u32, '8') << 16) | (@as(u32, '0') << 8) | @as(u32, '2') => 0.75,
        (@as(u32, '7') << 24) | (@as(u32, '9') << 16) | (@as(u32, '9') << 8) | @as(u32, '5') => 0.85,
        (@as(u32, '4') << 24) | (@as(u32, '5') << 16) | (@as(u32, '1') << 8) | @as(u32, '1') => 0.35,
        (@as(u32, '5') << 24) | (@as(u32, '3') << 16) | (@as(u32, '1') << 8) | @as(u32, '1') => 0.25,
        (@as(u32, '5') << 24) | (@as(u32, '9') << 16) | (@as(u32, '9') << 8) | @as(u32, '9') => 0.50,
        else => 0.50,
    };
}

fn quantizeOne(v: f32) i16 {
    var s = @round(v * SCALE_F);
    if (s < -32767.0) s = -32767.0;
    if (s > 32767.0) s = 32767.0;
    return @intFromFloat(s);
}

fn setDim(v: *[DIMS]f32, q: *Vec, idx: usize, value: f32) void {
    v[idx] = value;
    q[idx] = quantizeOne(value);
}

fn vectorizeQuantized(p: *const Payload, v: *[DIMS]f32, q: *Vec) void {
    @memset(v, 0);
    @memset(q, 0);
    const requested = parseTs(&p.requested_at);
    setDim(v, q, 0, clamp01(p.amount / MAX_AMOUNT));
    setDim(v, q, 1, clamp01(@as(f32, @floatFromInt(p.installments)) / MAX_INSTALLMENTS));
    const amount_vs_avg = if (p.avg_amount > 0) clamp01((p.amount / p.avg_amount) / AMOUNT_VS_AVG_RATIO) else 0;
    setDim(v, q, 2, amount_vs_avg);
    setDim(v, q, 3, @as(f32, @floatFromInt(requested.hour)) / 23.0);
    setDim(v, q, 4, @as(f32, @floatFromInt(weekdayMon0(requested))) / 6.0);

    if (p.has_last_transaction) {
        if (p.has_last_ts) {
            const diff = @as(f32, @floatFromInt(minutesDiff(requested, parseTs(&p.last_tx_timestamp))));
            setDim(v, q, 5, clamp01(diff / MAX_MINUTES));
        } else {
            setDim(v, q, 5, -1.0);
        }
        setDim(v, q, 6, if (p.has_km_current) clamp01(p.km_from_current / MAX_KM) else -1.0);
    } else {
        setDim(v, q, 5, -1.0);
        setDim(v, q, 6, -1.0);
    }

    setDim(v, q, 7, clamp01(p.km_from_home / MAX_KM));
    setDim(v, q, 8, clamp01(@as(f32, @floatFromInt(p.tx_count_24h)) / MAX_TX_COUNT_24H));
    setDim(v, q, 9, if (p.is_online) 1.0 else 0.0);
    setDim(v, q, 10, if (p.card_present) 1.0 else 0.0);
    setDim(v, q, 11, if (isUnknownMerchant(p)) 1.0 else 0.0);
    setDim(v, q, 12, mccRisk(&p.mcc));
    setDim(v, q, 13, clamp01(p.merchant_avg_amount / MAX_MERCHANT_AVG_AMOUNT));
}

fn pairLess(a: Pair, b: Pair) bool {
    return a.dist < b.dist or (a.dist == b.dist and a.idx < b.idx);
}

fn sortCentroids(best: []Pair) void {
    var i: usize = 1;
    while (i < best.len) : (i += 1) {
        const item = best[i];
        var j = i;
        while (j > 0 and pairLess(item, best[j - 1])) : (j -= 1) {
            best[j] = best[j - 1];
        }
        best[j] = item;
    }
}

fn worstCentroid(best: []const Pair) struct { idx: usize, dist: i64 } {
    var worst_idx: usize = 0;
    var worst_dist = best[0].dist;
    var worst_value = best[0].idx;
    var i: usize = 1;
    while (i < best.len) : (i += 1) {
        if (best[i].dist > worst_dist or (best[i].dist == worst_dist and best[i].idx > worst_value)) {
            worst_idx = i;
            worst_dist = best[i].dist;
            worst_value = best[i].idx;
        }
    }
    return .{ .idx = worst_idx, .dist = worst_dist };
}

fn fillBestCentroids(cdist: []const i64, cap_in: usize, best: *[MAX_NPROBE]Pair) usize {
    var cap = cap_in;
    if (cap > MAX_NPROBE) cap = MAX_NPROBE;
    if (cap > cdist.len) cap = cdist.len;
    if (cap == 0) return 0;
    var worst_idx: usize = 0;
    var worst_dist: i64 = std.math.minInt(i64);
    var i: usize = 0;
    while (i < cap) : (i += 1) {
        best[i] = Pair{ .dist = cdist[i], .idx = @intCast(i) };
        if (cdist[i] >= worst_dist) {
            worst_idx = i;
            worst_dist = cdist[i];
        }
    }
    i = cap;
    while (i < cdist.len) : (i += 1) {
        if (cdist[i] < worst_dist) {
            best[worst_idx] = Pair{ .dist = cdist[i], .idx = @intCast(i) };
            const w = worstCentroid(best[0..cap]);
            worst_idx = w.idx;
            worst_dist = w.dist;
        }
    }
    sortCentroids(best[0..cap]);
    return cap;
}

fn insertCand(arr: *[K_RERANK]Pair, len: *usize, dist: i64, idx: u32) void {
    if (len.* < K_RERANK) {
        var i = len.*;
        while (i > 0 and arr[i - 1].dist > dist) : (i -= 1) {
            arr[i] = arr[i - 1];
        }
        arr[i] = Pair{ .dist = dist, .idx = idx };
        len.* += 1;
    } else if (dist < arr[K_RERANK - 1].dist) {
        var i: usize = K_RERANK - 1;
        while (i > 0 and arr[i - 1].dist > dist) : (i -= 1) {
            arr[i] = arr[i - 1];
        }
        arr[i] = Pair{ .dist = dist, .idx = idx };
    }
}

fn insertTop(arr: *[KNN_K]Top, len: *usize, dist: f32, label: u8) void {
    if (len.* < KNN_K) {
        var i = len.*;
        while (i > 0 and arr[i - 1].dist > dist) : (i -= 1) {
            arr[i] = arr[i - 1];
        }
        arr[i] = Top{ .dist = dist, .label = label };
        len.* += 1;
    } else if (dist < arr[KNN_K - 1].dist) {
        var i: usize = KNN_K - 1;
        while (i > 0 and arr[i - 1].dist > dist) : (i -= 1) {
            arr[i] = arr[i - 1];
        }
        arr[i] = Top{ .dist = dist, .label = label };
    }
}

fn scanCentroid(idx: *const Index, q: *const Vec, centroid: usize, cand: *[K_RERANK]Pair, filled: *usize, scratch: *[SCAN_CHUNK]i64) void {
    if (centroid >= idx.cells.len) return;
    const cell = idx.cells[centroid];
    const start: usize = cell.start;
    const count: usize = cell.count;
    if (start + count > idx.num_vectors) return;
    const block_start: usize = cell.block_start;
    const block_count: usize = cell.block_count;
    if (block_start + block_count > idx.blocks_len) return;

    var rel_block: usize = 0;
    while (rel_block < block_count) : (rel_block += 1) {
        const local_off = rel_block * BLOCK_SIZE;
        if (local_off >= count) break;
        var n = count - local_off;
        if (n > BLOCK_SIZE) n = BLOCK_SIZE;
        if (n > SCAN_CHUNK) n = SCAN_CHUNK;

        if (filled.* == K_RERANK) {
            const bound = lower_bound_block_i16(q, &idx.blocks[block_start + rel_block]);
            if (bound >= cand[K_RERANK - 1].dist) continue;
        }

        const off = start + local_off;
        distances_to_slice_i16(q, idx.vectors.ptr + off, n, scratch);
        var j: usize = 0;
        while (j < n) : (j += 1) {
            const d = scratch[j];
            if (filled.* < K_RERANK or d < cand[K_RERANK - 1].dist) {
                insertCand(cand, filled, d, @intCast(off + j));
            }
        }
    }
}

fn scanCentroidRange(idx: *const Index, q: *const Vec, best: *const [MAX_NPROBE]Pair, from: usize, to: usize, cand: *[K_RERANK]Pair, filled: *usize, scratch: *[SCAN_CHUNK]i64) void {
    var b = from;
    while (b < to) : (b += 1) scanCentroid(idx, q, best[b].idx, cand, filled, scratch);
}

fn rerankCandidates(idx: *const Index, vector: *const [DIMS]f32, cand: *const [K_RERANK]Pair, filled: usize) u8 {
    var top: [KNN_K]Top = undefined;
    for (&top) |*t| t.* = Top{ .dist = std.math.floatMax(f32), .label = 0 };
    var tfill: usize = 0;
    var c: usize = 0;
    while (c < filled) : (c += 1) {
        const vi: usize = cand[c].idx;
        const vec = &idx.vectors[vi];
        var d: f32 = 0;
        var i: usize = 0;
        while (i < DIMS) : (i += 1) {
            const x = @as(f32, @floatFromInt(vec[i])) / SCALE_F;
            const e = vector[i] - x;
            d += e * e;
        }
        if (tfill < KNN_K or d < top[KNN_K - 1].dist) insertTop(&top, &tfill, d, idx.labels[vi]);
    }
    var fraud: u8 = 0;
    var i: usize = 0;
    while (i < tfill) : (i += 1) {
        if (top[i].label == 1) fraud += 1;
    }
    return fraud;
}

fn isAmbiguous(fraud: u8, min: u8, max: u8) bool {
    return fraud >= min and fraud <= max;
}

fn indexQueryQuantized(idx: *const Index, v: *const [DIMS]f32, q: *const Vec, opts: QueryOptions) u8 {
    var nc = idx.num_centroids;
    if (nc > MAX_CENTROIDS) nc = MAX_CENTROIDS;
    var probe = opts.nprobe;
    if (probe < 1) probe = 1;
    if (probe > MAX_NPROBE) probe = MAX_NPROBE;
    if (probe > nc) probe = nc;
    var adaptive_probe = opts.repair_probe;
    if (adaptive_probe < probe) adaptive_probe = probe;
    if (adaptive_probe > MAX_NPROBE) adaptive_probe = MAX_NPROBE;
    if (adaptive_probe > nc) adaptive_probe = nc;

    var cdist: [MAX_CENTROIDS]i64 = undefined;
    var best: [MAX_NPROBE]Pair = undefined;
    var cand: [K_RERANK]Pair = undefined;
    var scratch: [SCAN_CHUNK]i64 = undefined;
    for (&best) |*p| p.* = Pair{ .dist = std.math.maxInt(i64), .idx = 0 };
    for (&cand) |*p| p.* = Pair{ .dist = std.math.maxInt(i64), .idx = 0 };

    distances_to_slice_i16(q, idx.centroids.ptr, nc, &cdist);
    _ = fillBestCentroids(cdist[0..nc], probe, &best);

    var filled: usize = 0;
    scanCentroidRange(idx, q, &best, 0, probe, &cand, &filled, &scratch);
    var fraud = rerankCandidates(idx, v, &cand, filled);

    if (adaptive_probe > probe and isAmbiguous(fraud, opts.repair_min, opts.repair_max)) {
        _ = fillBestCentroids(cdist[0..nc], adaptive_probe, &best);
        scanCentroidRange(idx, q, &best, probe, adaptive_probe, &cand, &filled, &scratch);
        fraud = rerankCandidates(idx, v, &cand, filled);
    }
    return fraud;
}

fn contentLength(headers: []const u8) ?usize {
    const keys = [_][]const u8{ "Content-Length:", "content-length:" };
    for (keys) |key| {
        if (std.mem.indexOf(u8, headers, key)) |p| {
            var i = p + key.len;
            while (i < headers.len and (headers[i] == ' ' or headers[i] == '\t')) : (i += 1) {}
            var value: usize = 0;
            var saw = false;
            while (i < headers.len and headers[i] >= '0' and headers[i] <= '9') : (i += 1) {
                value = value * 10 + @as(usize, headers[i] - '0');
                saw = true;
            }
            if (saw) return value;
        }
    }
    return null;
}

fn requestPathIs(buf: []const u8, hdr_end: usize, want: []const u8) bool {
    const first_rel = std.mem.indexOfScalar(u8, buf[0..hdr_end], ' ') orelse return false;
    const start = first_rel + 1;
    const second_rel = std.mem.indexOfScalar(u8, buf[start..hdr_end], ' ') orelse return false;
    const path = buf[start .. start + second_rel];
    return std.mem.eql(u8, path, want);
}

const ParseKind = enum { need, ready, notfound, fraud };
const RequestParse = struct {
    kind: ParseKind,
    consumed: usize = 0,
    body_off: usize = 0,
    body_len: usize = 0,
};

fn parseRequest(buf: []const u8) RequestParse {
    const hdr_rel = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return .{ .kind = .need };
    const hdr_end = hdr_rel + 4;
    if (buf.len == 0) return .{ .kind = .need };
    if (buf[0] == 'P') {
        const cl = contentLength(buf[0..hdr_end]) orelse 0;
        const total = hdr_end + cl;
        if (buf.len < total) return .{ .kind = .need };
        return .{ .kind = .fraud, .consumed = total, .body_off = hdr_end, .body_len = cl };
    }
    if (buf[0] == 'G') {
        if (requestPathIs(buf, hdr_end, "/ready")) return .{ .kind = .ready, .consumed = hdr_end };
        return .{ .kind = .notfound, .consumed = hdr_end };
    }
    return .{ .kind = .notfound, .consumed = hdr_end };
}

const R0 = "HTTP/1.1 200 OK\r\nContent-Length:35\r\n\r\n{\"approved\":true,\"fraud_score\":0.0}";
const R1 = "HTTP/1.1 200 OK\r\nContent-Length:35\r\n\r\n{\"approved\":true,\"fraud_score\":0.2}";
const R2 = "HTTP/1.1 200 OK\r\nContent-Length:35\r\n\r\n{\"approved\":true,\"fraud_score\":0.4}";
const R3 = "HTTP/1.1 200 OK\r\nContent-Length:36\r\n\r\n{\"approved\":false,\"fraud_score\":0.6}";
const R4 = "HTTP/1.1 200 OK\r\nContent-Length:36\r\n\r\n{\"approved\":false,\"fraud_score\":0.8}";
const R5 = "HTTP/1.1 200 OK\r\nContent-Length:36\r\n\r\n{\"approved\":false,\"fraud_score\":1.0}";
const READY = "HTTP/1.1 200 OK\r\nContent-Length:0\r\n\r\n";
const NOTFOUND = "HTTP/1.1 404 Not Found\r\nContent-Length:0\r\n\r\n";

fn fullResponse(fraud_count: usize) []const u8 {
    return switch (fraud_count) {
        0 => R0,
        1 => R1,
        2 => R2,
        3 => R3,
        4 => R4,
        5 => R5,
        else => R0,
    };
}

fn scoreBody(body: []const u8, idx: *const Index, opts: QueryOptions) usize {
    const payload = parsePayload(body) orelse return 0;
    var v: [DIMS]f32 = undefined;
    var q: Vec = undefined;
    vectorizeQuantized(&payload, &v, &q);
    return indexQueryQuantized(idx, &v, &q, opts);
}

fn handleClient(fd: c_int, conn: *Conn, idx: *const Index, opts: QueryOptions) bool {
    while (true) {
        if (conn.len == CONN_BUF_CAP) return false;
        var cap = CONN_BUF_CAP - conn.len;
        if (cap > READ_CHUNK) cap = READ_CHUNK;
        const n = zig_read_nb(fd, conn.buf[conn.len..].ptr, cap);
        if (n > 0) {
            conn.len += @intCast(n);
            if (@as(usize, @intCast(n)) < cap) break;
            continue;
        }
        if (n == -2) break;
        return false;
    }
    if (conn.len == 0) return true;

    var start: usize = 0;
    while (start < conn.len) {
        const p = parseRequest(conn.buf[start..conn.len]);
        if (p.kind == .need) break;
        const out = switch (p.kind) {
            .ready => READY,
            .notfound => NOTFOUND,
            .fraud => blk: {
                const fc = scoreBody(conn.buf[start + p.body_off .. start + p.body_off + p.body_len], idx, opts);
                break :blk fullResponse(fc);
            },
            .need => R0,
        };
        if (zig_write_all_nb(fd, out.ptr, out.len) == 0) return false;
        start += p.consumed;
    }

    if (start > 0) {
        if (start == conn.len) {
            conn.len = 0;
        } else {
            std.mem.copyForwards(u8, conn.buf[0 .. conn.len - start], conn.buf[start..conn.len]);
            conn.len -= start;
        }
    }
    return true;
}

fn connTableInit() void {
    conn_pool_len = POOL_CAP;
    var i: usize = 0;
    while (i < POOL_CAP) : (i += 1) {
        conn_pool[i] = &conn_pool_storage[i];
        conn_pool_storage[i].len = 0;
    }
}

fn connInsert(fd: c_int) bool {
    if (fd < 0 or fd >= MAX_FD_SLOTS) return false;
    if (conn_pool_len == 0) return false;
    conn_pool_len -= 1;
    const c = conn_pool[conn_pool_len];
    c.len = 0;
    conn_slots[@intCast(fd)] = c;
    return true;
}

fn connGet(fd: c_int) ?*Conn {
    if (fd < 0 or fd >= MAX_FD_SLOTS) return null;
    return conn_slots[@intCast(fd)];
}

fn connRemove(fd: c_int) void {
    if (fd < 0 or fd >= MAX_FD_SLOTS) return;
    const idx: usize = @intCast(fd);
    const c = conn_slots[idx] orelse return;
    conn_slots[idx] = null;
    c.len = 0;
    if (conn_pool_len < POOL_CAP) {
        conn_pool[conn_pool_len] = c;
        conn_pool_len += 1;
    }
}

fn isControlFd(controls: []const c_int, fd: c_int) ?usize {
    for (controls, 0..) |cfd, i| {
        if (cfd == fd) return i;
    }
    return null;
}

fn closeClient(epfd: c_int, fd: c_int) void {
    _ = zig_epoll_del(epfd, fd);
    connRemove(fd);
    zig_close_fd(fd);
}

fn drainControl(channel: c_int, epfd: c_int, idx: *const Index, opts: QueryOptions) bool {
    while (true) {
        const r = zig_recv_fd_nb(channel);
        if (r.kind == 1) return true;
        if (r.kind == 2) return false;
        const fd = r.fd;
        zig_set_nonblocking(fd);
        zig_set_tcp_nodelay(fd);
        zig_set_quickack(fd);
        if (zig_epoll_add(epfd, fd, EPOLLIN, @intCast(fd)) < 0 or !connInsert(fd)) {
            zig_close_fd(fd);
            continue;
        }
        const c = connGet(fd);
        const keep = c != null and handleClient(fd, c.?, idx, opts);
        if (!keep) closeClient(epfd, fd);
    }
}

fn warmUp(idx: *const Index, opts: QueryOptions) void {
    const count: usize = @intCast(zig_env_int("API_WARMUP_QUERIES", 2048));
    var acc: u8 = 0;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var v: [DIMS]f32 = [_]f32{0} ** DIMS;
        var q: Vec = [_]i16{0} ** DIMS;
        var d: usize = 0;
        while (d < REAL_DIMS) : (d += 1) {
            v[d] = @as(f32, @floatFromInt((i * 131 + d * 17) % 1000)) / 1000.0;
        }
        if ((i & 3) == 0) {
            v[5] = -1.0;
            v[6] = -1.0;
        }
        var j: usize = 0;
        while (j < DIMS) : (j += 1) q[j] = quantizeOne(v[j]);
        acc ^= indexQueryQuantized(idx, &v, &q, opts);
    }
    std.mem.doNotOptimizeAway(acc);
}

fn run(socket_path: [*:0]const u8, idx: *const Index, opts: QueryOptions) !void {
    const backlog = zig_env_int("LISTEN_BACKLOG", 4096);
    const kind = zig_getenv("CONTROL_SOCKET_KIND");
    const seqpacket: c_int = if (kind != null and std.mem.eql(u8, std.mem.span(kind.?), "stream")) 0 else 1;

    const listener = zig_uds_listener(socket_path, backlog, seqpacket);
    if (listener < 0) return error.ListenerFailed;
    zig_set_nonblocking(listener);

    const epfd = zig_epoll_create();
    if (epfd < 0) return error.EpollFailed;
    if (zig_epoll_add(epfd, listener, EPOLLIN, LISTEN_TOKEN) < 0) return error.EpollAddFailed;

    var controls: [64]c_int = undefined;
    var controls_len: usize = 0;
    var events: [MAX_EVENTS]ZigEvent = undefined;
    connTableInit();
    const idle_us = zig_env_int("EPOLL_IDLE_US", 40);

    while (true) {
        const n = zig_epoll_wait_us(epfd, &events, MAX_EVENTS, idle_us);
        if (n < 0) continue;
        var i: usize = 0;
        while (i < @as(usize, @intCast(n))) : (i += 1) {
            const token = events[i].data;
            if (token == LISTEN_TOKEN) {
                while (true) {
                    const fd = zig_accept_nb(listener);
                    if (fd < 0) break;
                    if (controls_len < controls.len and zig_epoll_add(epfd, fd, EPOLLIN, @intCast(fd)) == 0) {
                        controls[controls_len] = fd;
                        controls_len += 1;
                    } else {
                        zig_close_fd(fd);
                    }
                }
                continue;
            }

            const fd: c_int = @intCast(token);
            if (isControlFd(controls[0..controls_len], fd)) |pos| {
                if (!drainControl(fd, epfd, idx, opts)) {
                    _ = zig_epoll_del(epfd, fd);
                    zig_close_fd(fd);
                    controls[pos] = controls[controls_len - 1];
                    controls_len -= 1;
                }
                continue;
            }

            const c = connGet(fd);
            const keep = c != null and handleClient(fd, c.?, idx, opts);
            if (!keep) closeClient(epfd, fd);
        }
    }
}

pub fn main() !void {
    zig_ignore_sigpipe();
    const index_path = zig_getenv("INDEX_PATH") orelse "/data/index.bin";
    const api_socket = zig_getenv("API_SOCKET") orelse {
        std.debug.print("[api-zig] API_SOCKET is required\n", .{});
        return error.MissingApiSocket;
    };

    var nprobe = zig_env_int("NPROBE", 10);
    var repair_probe = zig_env_int("REPAIR_PROBE", 48);
    var repair_min = zig_env_int("REPAIR_MIN", 1);
    var repair_max = zig_env_int("REPAIR_MAX", 4);
    if (nprobe < 1) nprobe = 1;
    if (repair_probe < nprobe) repair_probe = nprobe;
    if (repair_min < 0) repair_min = 0;
    if (repair_min > KNN_K) repair_min = KNN_K;
    if (repair_max < repair_min) repair_max = repair_min;
    if (repair_max > KNN_K) repair_max = KNN_K;
    const opts = QueryOptions{
        .nprobe = @intCast(nprobe),
        .repair_probe = @intCast(repair_probe),
        .repair_min = @intCast(repair_min),
        .repair_max = @intCast(repair_max),
    };

    const fd = zig_open_ro(index_path);
    if (fd < 0) return error.OpenIndexFailed;
    const file_len_raw = zig_file_size(fd);
    if (file_len_raw <= 0) return error.StatIndexFailed;
    const file_len: usize = @intCast(file_len_raw);
    const mmap_ptr = zig_mmap_ro(fd, file_len) orelse return error.MmapFailed;
    zig_close_fd(fd);
    zig_madvise_mlock(mmap_ptr, file_len);
    const data: []const u8 = @as([*]const u8, @ptrCast(mmap_ptr))[0..file_len];

    var warm: u8 = 0;
    var off: usize = 0;
    while (off < data.len) : (off += 4096) warm ^= data[off];
    std.mem.doNotOptimizeAway(warm);

    const idx = indexFromBytes(data) orelse return error.InvalidIndex;
    warmUp(&idx, opts);
    std.debug.print("[api-zig] index {d} vectors, nprobe={d}, repair_probe={d}, socket={s}\n", .{
        idx.num_vectors,
        opts.nprobe,
        opts.repair_probe,
        std.mem.span(api_socket),
    });
    try run(api_socket, &idx, opts);
}
