const std = @import("std");
const fmt = @import("fmt.zig");
const walk = @import("walk.zig");

const assert = std.debug.assert;

pub const FolderTotalEntry = struct {
    name_off: u32,
    name_len: u16,
    totals: fmt.Totals,
};

pub const FolderTotals = struct {
    items: []FolderTotalEntry = &.{},
    names: []u8 = &.{},

    pub fn deinit(self: *FolderTotals, gpa: std.mem.Allocator) void {
        if (self.items.len > 0) gpa.free(self.items);
        if (self.names.len > 0) gpa.free(self.names);
        self.* = .{};
    }

    pub fn nameOf(self: *const FolderTotals, e: FolderTotalEntry) []const u8 {
        return self.names[e.name_off..][0..e.name_len];
    }

    pub fn find(self: *const FolderTotals, name: []const u8) ?fmt.Totals {
        for (self.items) |e| {
            if (std.mem.eql(u8, self.nameOf(e), name)) return e.totals;
        }
        return null;
    }
};

pub const Index = struct {
    map: []align(std.heap.page_size_min) const u8,
    n: usize,
    d: usize,
    u: usize,
    names_len: usize,
    nbig: usize,
    ntri_posts: usize,
    nhead_posts: usize,
    nby_key: usize,
    words: usize,
    zones_len: usize,
    event_id: u64,
    synced_at: u32,
    by_key_cover: i32,
    top_prior: i8,
    off: [fmt.NZSEC]usize,

    pub fn load(path: []const u8) !Index {
        const map = try fmt.mmapFile(path);
        errdefer fmt.unmapFile(map);
        if (map.len < fmt.HDR) return error.InvalidIndex;
        const f = fmt.readHeaderFields(13, map, fmt.MAGIC_ZSIDX) orelse return error.InvalidMagic;
        const n = std.math.cast(usize, f[0]) orelse return error.InvalidIndex;
        const d = std.math.cast(usize, f[1]) orelse return error.InvalidIndex;
        const u = std.math.cast(usize, f[2]) orelse return error.InvalidIndex;
        const names_len = std.math.cast(usize, f[3]) orelse return error.InvalidIndex;
        const event_id = f[4];
        const synced_at = std.math.cast(u32, f[5]) orelse return error.InvalidIndex;
        const nbig = std.math.cast(usize, f[6]) orelse return error.InvalidIndex;
        const ntri_posts = std.math.cast(usize, f[7]) orelse return error.InvalidIndex;
        const nhead_posts = std.math.cast(usize, f[8]) orelse return error.InvalidIndex;
        const nby_key = std.math.cast(usize, f[9]) orelse return error.InvalidIndex;
        const cover_i64: i64 = @bitCast(f[10]);
        const by_key_cover = std.math.cast(i32, cover_i64) orelse return error.InvalidIndex;
        if (f[11] > std.math.maxInt(u8)) return error.InvalidIndex;
        const top_prior: i8 = @bitCast(@as(u8, @intCast(f[11])));
        const nmarked = std.math.cast(usize, f[12]) orelse return error.InvalidIndex;
        if (n == 0 or n > std.math.maxInt(u32) or d == 0 or d > n or u > std.math.maxInt(u32) - 1 or
            names_len > std.math.maxInt(u32) or ntri_posts > std.math.maxInt(u32) or
            nhead_posts != u or nby_key > u or nmarked > n)
        {
            return error.InvalidIndex;
        }

        const lay = try fmt.computeLayout(fmt.NZSEC, try fmt.zsectionLens(
            n,
            d,
            u,
            names_len,
            nbig,
            ntri_posts,
            nhead_posts,
            nby_key,
            nmarked,
        ));
        if (map.len < lay.total) return error.TruncatedIndex;
        const idx: Index = .{
            .map = map,
            .n = n,
            .d = d,
            .u = u,
            .names_len = names_len,
            .nbig = nbig,
            .ntri_posts = ntri_posts,
            .nhead_posts = nhead_posts,
            .nby_key = nby_key,
            .words = std.math.divCeil(usize, u, 64) catch unreachable,
            .zones_len = std.math.divCeil(usize, n, fmt.ZONE) catch unreachable,
            .event_id = event_id,
            .synced_at = synced_at,
            .by_key_cover = by_key_cover,
            .top_prior = top_prior,
            .off = lay.off,
        };
        if (!fmt.checkMonotonicOffsets(idx.trigramOff(), ntri_posts) or
            !fmt.checkMonotonicOffsets(idx.headOff(), nhead_posts) or
            !fmt.checkMonotonicOffsets(idx.nameOff(), names_len) or
            !fmt.checkMonotonicOffsets(idx.nameEntsOff(), n))
        {
            return error.InvalidIndex;
        }
        if (!idx.checkTopology()) return error.InvalidIndex;
        return idx;
    }

    fn checkTopology(self: *const Index) bool {
        assert(self.n > 0);
        assert(self.d > 0 and self.d <= self.n);
        for (self.parent()) |p| {
            if (p >= self.d) return false;
        }
        for (self.entName()) |id| {
            if (id >= self.u) return false;
        }
        for (self.nameEnts()) |e| {
            if (e >= self.n) return false;
        }
        const de = self.dirEntry();
        const dp = self.dirParent();
        const ds = self.dirStart();
        const dl = self.dirLen();
        if (dp[0] != 0) return false;
        for (0..self.d) |k| {
            if (de[k] >= self.n) return false;
            if (k > 0 and dp[k] >= k) return false;
            if (ds[k] > self.n or dl[k] > self.n - ds[k]) return false;
        }
        return true;
    }

    pub fn deinit(self: *Index) void {
        fmt.unmapFile(self.map);
    }

    pub fn bytes(self: *const Index) usize {
        return self.map.len;
    }

    fn slice(self: *const Index, comptime T: type, sec: fmt.ZSec, count: usize) []const T {
        const ptr: [*]const T = @ptrCast(@alignCast(self.map.ptr + self.off[@backingInt(sec)]));
        return ptr[0..count];
    }

    pub fn trigramOff(self: *const Index) []const u32 {
        return self.slice(u32, .trigram_off, fmt.TRIGRAM_BUCKETS + 1);
    }

    pub fn trigramPosts(self: *const Index) []const u32 {
        return self.slice(u32, .trigram_posts, self.ntri_posts);
    }

    pub fn trigramSlice(self: *const Index, tri: u32) []const u32 {
        const o = self.trigramOff();
        return self.trigramPosts()[o[tri]..o[tri + 1]];
    }

    pub fn headOff(self: *const Index) []const u32 {
        return self.slice(u32, .head_off, fmt.HEAD_BUCKETS + 1);
    }

    pub fn headPosts(self: *const Index) []const u32 {
        return self.slice(u32, .head_posts, self.nhead_posts);
    }

    pub fn headSlice(self: *const Index, cls: u6) []const u32 {
        const o = self.headOff();
        return self.headPosts()[o[cls]..o[@as(usize, cls) + 1]];
    }

    pub fn byKey(self: *const Index) []const u32 {
        return self.slice(u32, .by_key, self.nby_key);
    }

    pub fn nameBits(self: *const Index) []const u64 {
        return self.slice(u64, .name_bits, self.words * fmt.NBITMAPS);
    }

    pub fn bitmap(self: *const Index, b: usize) []const u64 {
        return self.nameBits()[b * self.words ..][0..self.words];
    }

    pub fn classCounts(self: *const Index) []const u32 {
        return self.slice(u32, .class_counts, fmt.CLASSES * 2)[0..fmt.CLASSES];
    }

    pub fn doubleCounts(self: *const Index) []const u32 {
        return self.slice(u32, .class_counts, fmt.CLASSES * 2)[fmt.CLASSES .. fmt.CLASSES * 2];
    }

    pub fn nameOff(self: *const Index) []const u32 {
        return self.slice(u32, .name_off, self.u + 1);
    }

    pub fn names(self: *const Index) []const u8 {
        return self.slice(u8, .names, self.names_len + 64);
    }

    pub fn nameInfo(self: *const Index) []const fmt.NameInfo {
        return self.slice(fmt.NameInfo, .name_info, self.u);
    }

    pub fn namePrior(self: *const Index) []const i8 {
        return self.slice(i8, .name_prior, self.u);
    }

    pub fn nameExt(self: *const Index) []const u8 {
        return self.slice(u8, .name_ext, self.u);
    }

    pub fn extTable(self: *const Index) []const [16]u8 {
        return self.slice([16]u8, .exts, 256);
    }

    pub fn extSlot(self: *const Index, e: []const u8) u8 {
        const t = self.extTable();
        for (1..255) |i| {
            if (t[i][0] == e.len and std.mem.eql(u8, t[i][1 .. 1 + e.len], e)) {
                return @intCast(i);
            }
        }
        return 255;
    }

    pub fn nameEntsOff(self: *const Index) []const u32 {
        return self.slice(u32, .name_ents_off, self.u + 1);
    }

    pub fn nameEnts(self: *const Index) []const u32 {
        return self.slice(u32, .name_ents, self.n);
    }

    pub fn entName(self: *const Index) []const u32 {
        return self.slice(u32, .ent_name, self.n);
    }

    pub fn kind(self: *const Index) []const u8 {
        return self.slice(u8, .kind, self.n);
    }

    pub fn parent(self: *const Index) []const u32 {
        return self.slice(u32, .parent, self.n);
    }

    pub fn sizeRaw(self: *const Index) []const u32 {
        return self.slice(u32, .size, self.n);
    }

    pub fn allocRaw(self: *const Index) []const u32 {
        return self.slice(u32, .alloc, self.n);
    }

    pub fn mtime(self: *const Index) []const u32 {
        return self.slice(u32, .mtime, self.n);
    }

    pub fn dirEntry(self: *const Index) []const u32 {
        return self.slice(u32, .dir_entry, self.d);
    }

    pub fn dirStart(self: *const Index) []const u32 {
        return self.slice(u32, .dir_start, self.d);
    }

    pub fn dirLen(self: *const Index) []const u32 {
        return self.slice(u32, .dir_len, self.d);
    }

    pub fn dirEnd(self: *const Index) []const u32 {
        return self.slice(u32, .dir_end, self.d);
    }

    pub fn dirPrior(self: *const Index) []const i8 {
        return self.slice(i8, .dir_prior, self.d);
    }

    pub fn dirParent(self: *const Index) []const u32 {
        return self.slice(u32, .dir_parent, self.d);
    }

    pub fn dirBytes(self: *const Index) []const u64 {
        return self.slice(u64, .dir_bytes, self.d);
    }

    pub fn dirAlloc(self: *const Index) []const u64 {
        return self.slice(u64, .dir_alloc, self.d);
    }

    pub fn zones(self: *const Index) []const fmt.Zone {
        return self.slice(fmt.Zone, .zones, self.zones_len);
    }

    pub fn big(self: *const Index) []const u64 {
        return self.slice(u64, .big, self.nbig);
    }

    pub inline fn uname(self: *const Index, id: u32) []const u8 {
        const o = self.nameOff();
        return self.names()[o[id]..o[id + 1]];
    }

    pub inline fn unameWide(self: *const Index, id: u32) ?*const [64]u8 {
        const o = self.nameOff();
        const a = o[id];
        const b = o[id + 1];
        if (b - a > 64) return null;
        return @ptrCast(self.names().ptr + a);
    }

    pub inline fn name(self: *const Index, entry_idx: usize) []const u8 {
        return self.uname(self.entName()[entry_idx]);
    }

    pub inline fn sizeOf(self: *const Index, entry_idx: usize) u64 {
        return fmt.unpackSize(self.sizeRaw()[entry_idx], 1, self.big());
    }

    pub inline fn allocOf(self: *const Index, entry_idx: usize) u64 {
        return fmt.unpackSize(self.allocRaw()[entry_idx], fmt.ALLOC_UNIT, self.big());
    }

    pub fn dirOf(self: *const Index, entry: u32) ?u32 {
        const de = self.dirEntry();
        var lo: usize = 0;
        var hi: usize = de.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (de[mid] < entry) lo = mid + 1 else if (de[mid] > entry) hi = mid else return @intCast(mid);
        }
        return null;
    }

    pub fn children(self: *const Index, d: u32) struct { start: usize, end: usize } {
        const s = self.dirStart()[d];
        const l = self.dirLen()[d];
        return .{ .start = s, .end = s + l };
    }

    pub fn pathBuf(self: *const Index, i: usize, buf: []u8) ?[]const u8 {
        if (i == 0) {
            if (buf.len < 1) return null;
            buf[0] = '/';
            return buf[0..1];
        }
        assert(i < self.n);
        const de = self.dirEntry();
        const dp = self.dirParent();
        var start = buf.len;
        var entry: u32 = @intCast(i);
        var d = self.parent()[i];
        var steps: usize = 0;
        while (true) : (steps += 1) {
            assert(steps <= self.d);
            const nm = self.name(entry);
            if (start < nm.len + 1) return null;
            start -= nm.len;
            @memcpy(buf[start .. start + nm.len], nm);
            start -= 1;
            buf[start] = '/';
            if (d == 0) break;
            entry = de[d];
            d = dp[d];
        }
        const len = buf.len - start;
        std.mem.copyForwards(u8, buf[0..len], buf[start..]);
        assert(buf[0] == '/');
        return buf[0..len];
    }

    pub fn lookup(self: *const Index, path: []const u8) ?u32 {
        var e: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |comp| {
            const d = self.dirOf(e) orelse return null;
            const r = self.children(d);
            var lo: usize = r.start;
            var hi: usize = r.end;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (std.mem.order(u8, self.name(mid), comp) == .lt) lo = mid + 1 else hi = mid;
            }
            if (lo < r.end and std.mem.eql(u8, self.name(lo), comp)) {
                e = @intCast(lo);
            } else {
                var found: ?u32 = null;
                for (r.start..r.end) |c| {
                    if (std.ascii.eqlIgnoreCase(self.name(c), comp)) {
                        found = @intCast(c);
                        break;
                    }
                }
                e = found orelse return null;
            }
        }
        return e;
    }

    pub fn totals(self: *const Index, path: []const u8) ?fmt.Totals {
        const clean = trimTrailingSlash(path);
        const e = self.lookup(clean) orelse return null;
        const d = self.dirOf(e) orelse return null;
        return self.dirTotals(d);
    }

    pub fn dirTotals(self: *const Index, d: u32) fmt.Totals {
        const s = self.dirStart()[d];
        const e = self.dirEnd()[d];
        const r = self.children(d);
        var vis: u64 = 0;
        for (r.start..r.end) |c| {
            const nm = self.name(c);
            const k = self.kind()[c];
            if (nm.len > 0 and nm[0] != '.' and (k & walk.FLAG_HIDDEN) == 0) vis += 1;
        }
        return .{
            .bytes = self.dirBytes()[d],
            .allocated = self.dirAlloc()[d],
            .items = e - s,
            .visible = vis,
        };
    }

};

pub fn trimTrailingSlash(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

pub fn joinBuf(buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, dir, "/")) {
        if (1 + name.len > buf.len) return null;
        buf[0] = '/';
        @memcpy(buf[1 .. 1 + name.len], name);
        return buf[0 .. 1 + name.len];
    }
    if (dir.len + 1 + name.len > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = '/';
    @memcpy(buf[dir.len + 1 ..][0..name.len], name);
    return buf[0 .. dir.len + 1 + name.len];
}

pub fn joinAlloc(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, dir, "/")) return std.fmt.allocPrint(gpa, "/{s}", .{name});
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
}

pub fn hasPathPrefix(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, prefix, "/")) return path.len > 0 and path[0] == '/';
    return std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/');
}

pub fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}
