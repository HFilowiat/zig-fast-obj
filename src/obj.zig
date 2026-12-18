// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
// Directive parsing derived from fast_obj Version 1.3, MIT License,
// Copyright (c) 2018-2021 Richard Knight (full text in root.zig).
//! OBJ parsing

const std = @import("std");

const lex = @import("lex.zig");
const mtl = @import("mtl.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Vec2 = types.Vec2;
const Vec3 = types.Vec3;
const noIndex = types.noIndex;
const Group = types.Group;
const Index = types.Index;
const Material = types.Material;
const Mesh = types.Mesh;
const Texture = types.Texture;

const isNewline = lex.isNewline;
const isWhitespace = lex.isWhitespace;
const parseInt = lex.parseInt;
const parseFloat = lex.parseFloat;
const skipLine = lex.skipLine;
const skipName = lex.skipName;
const skipWhitespace = lex.skipWhitespace;
const stringConcat = lex.stringConcat;
const stringCopy = lex.stringCopy;
const stringEqual = lex.stringEqual;
const stringFixSeparators = lex.stringFixSeparators;

pub const Error = Allocator.Error || error{MissingMtl};

/// Errors from `parseTerminated`
pub const ParseError = Error || error{NotTerminated};

/// One preloaded material library, passed in `Options.mtls`.
pub const MtlEntry = struct {
    /// Library name as written in a `mtllib` line, optionally with the
    /// base path prepended. Lookup tries the joined path first, then
    /// the basename (see `Parser.findMtl`).
    name: []const u8,
    /// Raw .mtl file contents, borrowed for the duration of the parse.
    bytes: []const u8,
};

/// What to do when an OBJ references a material library that `Options`
/// can't resolve.
pub const MissingMtl = enum {
    /// Skip the `mtllib` line and keep going, like fast_obj does when it
    /// can't open the file (a later `usemtl` becomes a fallback material).
    skip,
    /// Fail the parse with `error.MissingMtl`.
    fail,
};

/// A fallback source of `.mtl` contents, consulted during the scan for
/// names that `singleMtl` and `mtls` didn't resolve (the filesystem layer
/// installs one, see `fs.readFileIn`).
pub const MtlLoader = struct {
    ctx: *anyopaque,
    /// Receives the joined path with separators normalized. Returns owned
    /// bytes, which the parser frees with `gpa` after reading the library,
    /// or `null` when the library doesn't exist (then `Options.missingMtl`
    /// decides).
    loadFn: *const fn (ctx: *anyopaque, gpa: Allocator, joined: []const u8) Allocator.Error!?[]u8,

    pub fn load(self: MtlLoader, gpa: Allocator, joined: []const u8) Allocator.Error!?[]u8 {
        return self.loadFn(self.ctx, gpa, joined);
    }
};

fn isPathSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Compares two paths treating '/' and '\' as equivalent.
fn pathEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y and !(isPathSep(x) and isPathSep(y))) return false;
    }
    return true;
}

/// Returns the component after the last '/' or '\'.
fn basenameAny(path: []const u8) []const u8 {
    const index = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[index + 1 ..];
}

/// Which vertex attributes the mesh keeps.
pub const Attributes = enum {
    /// Lex and store `v`, `vt` and `vn` (fast_obj's behavior).
    all,
    /// Skips `vt` and `vn` lines without lexing them. `mesh.texcoords`
    /// and `mesh.normals` stay empty and every corner reports `noIndex`
    /// for both. Leaves positions and vertex colors untouched.
    /// `Mesh.validate` accepts the result.
    positions_only,
};

/// Options for `parse` and `Parser.init`.
///
/// All slices are borrowed. They must stay valid for the duration of
/// parse. The returned mesh owns copies of the names and paths it needs.
/// Nothing here is referenced once `parse` returns.
pub const Options = struct {
    /// Base path prepended to `mtllib` and texture map references.
    base: []const u8 = "",

    /// Preloaded material libraries, matched against `base ++ mtllib`.
    /// The lookup tries the full joined path first, then the basename.
    mtls: []const MtlEntry = &.{},

    /// A single library parsed on the first `mtllib` directive, whatever
    /// name the line references (tinyobjloader's ParseFromString model).
    /// Skips later `mtllib` lines. Repeated directives don't duplicate the
    /// library's materials. Takes precedence over `mtls` when set.
    singleMtl: ?[]const u8 = null,

    /// Policy for libraries that aren't found.
    missingMtl: MissingMtl = .skip,

    /// Consulted for `mtllib` names neither `singleMtl` nor `mtls`
    /// resolved. Loading happens during the scan, which loads every name
    /// at most once (see `MtlLoader`).
    mtlLoader: ?MtlLoader = null,

    /// Vertex attributes to keep (see `Attributes`).
    attributes: Attributes = .all,
};

/// Whether `parseFace` is reading an `f` face or an `l` polyline.
const EntryKind = enum { face, line };

/// Lists at or above this size get hash lookups instead of linear scans.
const name_index_threshold = 16;

/// Lazy lookup tables for material and texture names.
const NameIndices = struct {
    materialIndex: std.StringHashMapUnmanaged(u32) = .empty,
    materialIndexSynced: usize = 0,
    textureIndex: std.StringHashMapUnmanaged(u32) = .empty,
    textureIndexSynced: usize = 0,
};

pub const Parser = struct {
    gpa: Allocator,

    /// Borrowed for parser lifetime. Points at `options.base` (null when
    /// the base path is empty).
    base: ?[]const u8 = null,

    options: Options = .{},

    // Growable backing storage (becomes Mesh's arrays at finalize)
    positions: std.ArrayList(Vec3) = .empty,
    texcoords: std.ArrayList(Vec2) = .empty,
    normals: std.ArrayList(Vec3) = .empty,
    colors: std.ArrayList(Vec3) = .empty,
    faceVertexCounts: std.ArrayList(u32) = .empty,
    faceMaterials: std.ArrayList(u32) = .empty,
    lineFlags: std.ArrayList(bool) = .empty,
    corners: std.ArrayList(Index) = .empty,
    materials: std.ArrayList(Material) = .empty,
    textures: std.ArrayList(Texture) = .empty,
    objects: std.ArrayList(Group) = .empty,
    groups: std.ArrayList(Group) = .empty,

    // Parse state (fast_obj's fastObjData)
    object: Group = .{},
    group: Group = .{},
    material: u32 = noIndex,

    /// True after this parse read `options.singleMtl`.
    singleMtlLoaded: bool = false,
    /// Indices into `options.mtls` that this parse already loaded.
    loadedMtls: std.ArrayList(u32) = .empty,
    /// Names resolved through `options.mtlLoader`, as owned copies. A
    /// repeated `mtllib` doesn't load the same library twice.
    loadedNames: std.ArrayList([]const u8) = .empty,
    /// Partial trailing line carried between `parseSlice` calls.
    pending: std.ArrayList(u8) = .empty,
    /// Lazy lookup tables for material and texture names.
    nameIndices: ?*NameIndices = null,

    pub fn init(gpa: Allocator, options: Options) Parser {
        return .{
            .gpa = gpa,
            .options = options,
            .base = if (options.base.len > 0) options.base else null,
        };
    }

    /// Borrows the base path from `Options` and doesn't free it here.
    pub fn deinit(self: *Parser) void {
        const gpa = self.gpa;

        if (self.object.name.len != 0) gpa.free(self.object.name);
        if (self.group.name.len != 0) gpa.free(self.group.name);

        types.freeGroups(gpa, self.objects.items);
        types.freeGroups(gpa, self.groups.items);
        types.freeMaterials(gpa, self.materials.items);
        types.freeTextures(gpa, self.textures.items);
        for (self.loadedNames.items) |name| gpa.free(name);

        self.objects.deinit(gpa);
        self.groups.deinit(gpa);
        self.materials.deinit(gpa);
        self.textures.deinit(gpa);
        self.positions.deinit(gpa);
        self.texcoords.deinit(gpa);
        self.normals.deinit(gpa);
        self.colors.deinit(gpa);
        self.faceVertexCounts.deinit(gpa);
        self.faceMaterials.deinit(gpa);
        self.lineFlags.deinit(gpa);
        self.corners.deinit(gpa);
        self.loadedMtls.deinit(gpa);
        self.loadedNames.deinit(gpa);
        self.pending.deinit(gpa);
        if (self.nameIndices) |cache| {
            cache.materialIndex.deinit(gpa);
            cache.textureIndex.deinit(gpa);
            gpa.destroy(cache);
        }

        self.* = .{ .gpa = gpa };
    }

    /// Appends a named object/group with entries, drops one without, then
    /// starts a fresh one at the current entry/corner position.
    fn flushGroupData(self: *Parser, entry: *Group, list: *std.ArrayList(Group)) Allocator.Error!void {
        if (entry.entryCount > 0) {
            try list.append(self.gpa, entry.*);
        } else if (entry.name.len != 0) {
            self.gpa.free(entry.name);
        }

        entry.* = .{};
        entry.entryOffset = self.faceVertexCounts.items.len;
        entry.indexOffset = self.corners.items.len;
    }

    fn flushObject(self: *Parser) Allocator.Error!void {
        try self.flushGroupData(&self.object, &self.objects);
    }

    fn flushGroup(self: *Parser) Allocator.Error!void {
        try self.flushGroupData(&self.group, &self.groups);
    }

    fn parseVertex(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = ptr;
        var v: Vec3 = undefined;

        p = parseFloat(p, &v[0]);
        p = parseFloat(p, &v[1]);
        p = parseFloat(p, &v[2]);

        const target = self.positions.items.len;
        try self.positions.append(self.gpa, v);

        p = skipWhitespace(p);
        if (!isNewline(p[0])) {
            var c: Vec3 = undefined;
            p = parseFloat(p, &c[0]);
            p = parseFloat(p, &c[1]);
            p = parseFloat(p, &c[2]);

            if (self.colors.items.len < target) {
                try self.colors.appendNTimes(
                    self.gpa,
                    .{ 1.0, 1.0, 1.0 },
                    target - self.colors.items.len,
                );
            }
            try self.colors.append(self.gpa, c);
        }

        return p;
    }

    /// `vt u v` (fast_obj's parse_texcoord).
    fn parseTexcoord(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = ptr;
        var v: Vec2 = undefined;

        p = parseFloat(p, &v[0]);
        p = parseFloat(p, &v[1]);

        try self.texcoords.append(self.gpa, v);

        return p;
    }

    /// `vn x y z` (fast_obj's parse_normal).
    fn parseNormal(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = ptr;
        var v: Vec3 = undefined;

        p = parseFloat(p, &v[0]);
        p = parseFloat(p, &v[1]);
        p = parseFloat(p, &v[2]);

        try self.normals.append(self.gpa, v);

        return p;
    }

    inline fn parseFace(self: *Parser, ptr: [*]const u8, kind: EntryKind) Error![*]const u8 {
        if (self.options.attributes == .all) {
            return self.parseFaceMode(ptr, kind, true);
        }
        return self.parseFaceMode(ptr, kind, false);
    }

    fn parseFaceMode(
        self: *Parser,
        ptr: [*]const u8,
        kind: EntryKind,
        comptime keep_attributes: bool,
    ) Error![*]const u8 {
        var p = skipWhitespace(ptr);
        var count: u32 = 0;
        const index_start = self.corners.items.len;
        try self.corners.ensureUnusedCapacity(self.gpa, 3);

        // Attribute arrays can't change while a single face is read.
        // Resolve the bases for negative indices once.
        const pcount: u32 = @intCast(self.positions.items.len);
        const tcount: u32 = @intCast(self.texcoords.items.len);
        const ncount: u32 = @intCast(self.normals.items.len);

        while (!isNewline(p[0])) {
            var vn: Index = .{ .position = noIndex };
            var v: i32 = 0;
            var t: i32 = 0;
            var n: i32 = 0;

            p = parseInt(p, &v);
            if (p[0] == '/') {
                p += 1;
                if (p[0] != '/') p = parseInt(p, &t);

                if (p[0] == '/') {
                    p += 1;
                    p = parseInt(p, &n);
                }
            }

            if (v < 0) {
                vn.position = pcount +% @as(u32, @bitCast(v));
            } else if (v > 0) {
                vn.position = @as(u32, @intCast(v)) - 1;
            } else {
                @branchHint(.unlikely);
                // Drop the whole malformed face, including corners
                // already appended for it.
                self.corners.shrinkRetainingCapacity(index_start);
                return p;
            }

            if (keep_attributes) {
                if (t < 0) {
                    vn.texcoord = tcount +% @as(u32, @bitCast(t));
                } else if (t > 0) {
                    vn.texcoord = @as(u32, @intCast(t)) - 1;
                }

                if (n < 0) {
                    vn.normal = ncount +% @as(u32, @bitCast(n));
                } else if (n > 0) {
                    vn.normal = @as(u32, @intCast(n)) - 1;
                }
            }

            if (self.corners.items.len < self.corners.capacity) {
                self.corners.appendAssumeCapacity(vn);
            } else {
                try self.corners.append(self.gpa, vn);
            }
            count += 1;

            p = skipWhitespace(p);
        }

        try self.faceVertexCounts.append(self.gpa, count);

        // Keep faceMaterials empty if no entry has a material, then
        // backfill earlier entries with noIndex the first time one appears.
        // Meshes without materials pay nothing per face.
        const material = self.material;
        if (material != noIndex and self.faceMaterials.items.len == 0) {
            try self.faceMaterials.appendNTimes(
                self.gpa,
                noIndex,
                self.faceVertexCounts.items.len - 1,
            );
        }
        if (material != noIndex or self.faceMaterials.items.len != 0) {
            try self.faceMaterials.append(self.gpa, material);
        }

        if (kind == .line or self.lineFlags.items.len != 0) {
            // when line info exists, ensure it uses aligned indexing
            // with other face data
            const skipped = self.faceVertexCounts.items.len - self.lineFlags.items.len;
            try self.lineFlags.appendNTimes(self.gpa, false, skipped - 1);
            try self.lineFlags.append(self.gpa, kind == .line);
        }

        self.group.entryCount += 1;
        self.object.entryCount += 1;

        return p;
    }

    fn parseObject(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = skipWhitespace(ptr);
        const s = p;
        p = skipName(p);
        const e = p;

        try self.flushObject();
        self.object.name = try stringCopy(self.gpa, s, e);

        return p;
    }

    /// `g <name>` (fast_obj's parse_group).
    fn parseGroup(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = skipWhitespace(ptr);
        const s = p;
        p = skipName(p);
        const e = p;

        try self.flushGroup();
        self.group.name = try stringCopy(self.gpa, s, e);

        return p;
    }

    fn findMaterialIndex(self: *Parser, s: [*]const u8, e: [*]const u8) Allocator.Error!?u32 {
        if (self.materials.items.len < name_index_threshold) {
            for (self.materials.items, 0..) |material, i| {
                if (stringEqual(material.name, s, e)) return @intCast(i);
            }
            return null;
        }
        const cache = self.nameIndices orelse blk: {
            const created = try self.gpa.create(NameIndices);
            created.* = .{};
            self.nameIndices = created;
            break :blk created;
        };
        if (cache.materialIndexSynced != self.materials.items.len) {
            for (self.materials.items[cache.materialIndexSynced..], cache.materialIndexSynced..) |material, i| {
                const gop = try cache.materialIndex.getOrPut(self.gpa, material.name);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
            }
            cache.materialIndexSynced = self.materials.items.len;
        }
        const key = s[0..(@intFromPtr(e) - @intFromPtr(s))];
        return cache.materialIndex.get(key);
    }

    /// Returns the first texture matching [s, e), or null.
    pub fn findTextureIndex(self: *Parser, s: [*]const u8, e: [*]const u8) Allocator.Error!?u32 {
        if (self.textures.items.len < name_index_threshold) {
            for (self.textures.items, 0..) |texture, i| {
                if (stringEqual(texture.name, s, e)) return @intCast(i);
            }
            return null;
        }
        const cache = self.nameIndices orelse blk: {
            const created = try self.gpa.create(NameIndices);
            created.* = .{};
            self.nameIndices = created;
            break :blk created;
        };
        if (cache.textureIndexSynced != self.textures.items.len) {
            for (self.textures.items[cache.textureIndexSynced..], cache.textureIndexSynced..) |texture, i| {
                const gop = try cache.textureIndex.getOrPut(self.gpa, texture.name);
                if (!gop.found_existing) gop.value_ptr.* = @intCast(i);
            }
            cache.textureIndexSynced = self.textures.items.len;
        }
        const key = s[0..(@intFromPtr(e) - @intFromPtr(s))];
        return cache.textureIndex.get(key);
    }

    fn parseUsemtl(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = skipWhitespace(ptr);
        const s = p;
        p = skipName(p);
        const e = p;

        // Out of line so the directive loop doesn't carry lookup setup.
        const found = try @call(.never_inline, Parser.findMaterialIndex, .{ self, s, e });
        const idx: usize = if (found) |value| @as(usize, value) else self.materials.items.len;

        if (idx == self.materials.items.len) {
            const name = try stringCopy(self.gpa, s, e);
            errdefer self.gpa.free(name);
            try self.materials.append(self.gpa, .{ .name = name, .fallback = true });
        }

        self.material = @intCast(idx);

        return p;
    }

    /// `mtllib <file>` (fast_obj's parse_mtllib) resolves the file name
    /// against `singleMtl`, the preloaded libraries in `Options.mtls` and
    /// finally `Options.mtlLoader`, then parses it. Like C, skips an
    /// unresolved library (leaving the `usemtl` fallbacks in place) unless
    /// `missingMtl` is `.fail`.
    fn parseMtllib(self: *Parser, ptr: [*]const u8) Error![*]const u8 {
        var p = skipWhitespace(ptr);
        const s = p;
        p = skipName(p);
        const e = p;

        if (self.options.singleMtl) |contents| {
            if (!self.singleMtlLoaded) {
                try mtl.readMtlLib(self, contents);
                self.singleMtlLoaded = true;
            }
            return p;
        }

        const lib = try stringConcat(self.gpa, self.base, s, e);
        defer self.gpa.free(lib);
        stringFixSeparators(lib);

        if (self.findMtl(lib)) |idx| {
            if (!self.mtlLoaded(idx)) {
                try self.loadedMtls.append(self.gpa, idx);
                try mtl.readMtlLib(self, self.options.mtls[idx].bytes);
            }
        } else if (self.options.mtlLoader) |loader| {
            if (!self.lazyMtlLoaded(lib)) {
                // Record the attempt first. The list owns the name from
                // here on. A repeated directive neither reloads a missing
                // library nor frees the copy twice.
                const name = try self.gpa.dupe(u8, lib);
                self.loadedNames.append(self.gpa, name) catch |err| {
                    self.gpa.free(name);
                    return err;
                };

                if (try loader.load(self.gpa, lib)) |lib_bytes| {
                    defer self.gpa.free(lib_bytes);
                    try mtl.readMtlLib(self, lib_bytes);
                } else if (self.options.missingMtl == .fail) {
                    return error.MissingMtl;
                }
            }
        } else if (self.options.missingMtl == .fail) {
            return error.MissingMtl;
        }

        return p;
    }

    /// True when this parse already loaded the entry at `idx`.
    fn mtlLoaded(self: *const Parser, idx: u32) bool {
        for (self.loadedMtls.items) |seen| {
            if (seen == idx) return true;
        }
        return false;
    }

    /// True when `options.mtlLoader` already loaded (or attempted) `joined`.
    fn lazyMtlLoaded(self: *const Parser, joined: []const u8) bool {
        for (self.loadedNames.items) |name| {
            if (pathEql(name, joined)) return true;
        }
        return false;
    }

    fn findMtl(self: *const Parser, joined: []const u8) ?u32 {
        for (self.options.mtls, 0..) |entry, idx| {
            if (pathEql(entry.name, joined)) return @intCast(idx);
        }

        const want = basenameAny(joined);
        for (self.options.mtls, 0..) |entry, idx| {
            if (pathEql(basenameAny(entry.name), want)) return @intCast(idx);
        }

        return null;
    }

    fn parseBuffer(self: *Parser, ptr: [*]const u8, end: [*]const u8) Error!void {
        var p = ptr;

        while (p != end) {
            p = skipWhitespace(p);

            switch (p[0]) {
                'v' => {
                    p += 1;
                    switch (p[0]) {
                        ' ', '\t' => {
                            p += 1;
                            p = try self.parseVertex(p);
                        },
                        't' => {
                            if (self.options.attributes == .all) {
                                p += 1;
                                p = try self.parseTexcoord(p);
                            } else {
                                // skipName stops before the newline. The
                                // loop's skipLine consumes the rest.
                                p = skipName(p);
                            }
                        },
                        'n' => {
                            if (self.options.attributes == .all) {
                                p += 1;
                                p = try self.parseNormal(p);
                            } else {
                                p = skipName(p);
                            }
                        },
                        else => {},
                    }
                },

                'f' => {
                    p += 1;
                    if (p[0] == ' ' or p[0] == '\t') {
                        p += 1;
                        p = try self.parseFace(p, .face);
                    }
                },

                'l' => {
                    p += 1;
                    if (p[0] == ' ' or p[0] == '\t') {
                        p += 1;
                        p = try self.parseFace(p, .line);
                    }
                },

                'o' => {
                    p += 1;
                    if (p[0] == ' ' or p[0] == '\t') {
                        p += 1;
                        p = try self.parseObject(p);
                    }
                },

                'g' => {
                    p += 1;
                    if (p[0] == ' ' or p[0] == '\t') {
                        p += 1;
                        p = try self.parseGroup(p);
                    }
                },

                'm' => {
                    p += 1;
                    if (p[0] == 't' and p[1] == 'l' and p[2] == 'l' and p[3] == 'i' and p[4] == 'b' and isWhitespace(p[5])) {
                        p = try self.parseMtllib(p + 5);
                    }
                },

                'u' => {
                    p += 1;
                    if (p[0] == 's' and p[1] == 'e' and p[2] == 'm' and p[3] == 't' and p[4] == 'l' and isWhitespace(p[5])) {
                        // Out of line to keep the directive loop compact.
                        p = try @call(.never_inline, Parser.parseUsemtl, .{ self, p + 5 });
                    }
                },

                // Skips comment lines and unknown directives whole.
                else => {},
            }

            p = skipLine(p);
        }

        // Fill the remaining slots in the colors array, like the tail of
        // C's parse_buffer. Once any vertex carries a color, pad every
        // later uncolored vertex white.
        if (self.colors.items.len > 0) {
            try self.colors.appendNTimes(
                self.gpa,
                .{ 1.0, 1.0, 1.0 },
                self.positions.items.len - self.colors.items.len,
            );
        }
    }

    /// Public incremental entry point. Parses one chunk, which may
    /// split a line across calls. Complete lines parse in place. An
    /// incomplete trailing line is copied and held until the next chunk
    /// or `finalize`.
    pub fn parseSlice(self: *Parser, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;

        var input = bytes;

        if (self.pending.items.len != 0) {
            const nl = std.mem.indexOfScalar(u8, input, '\n') orelse {
                try self.pending.appendSlice(self.gpa, input);
                return;
            };
            try self.pending.appendSlice(self.gpa, input[0 .. nl + 1]);
            try self.parseBuffer(self.pending.items.ptr, self.pending.items.ptr + self.pending.items.len);
            self.pending.clearRetainingCapacity();

            input = input[nl + 1 ..];
            if (input.len == 0) return;
        }

        if (input[input.len - 1] == '\n') {
            try self.parseBuffer(input.ptr, input.ptr + input.len);
            return;
        }

        const last = std.mem.lastIndexOfScalar(u8, input, '\n') orelse {
            try self.pending.appendSlice(self.gpa, input);
            return;
        };

        try self.parseBuffer(input.ptr, input.ptr + last + 1);
        try self.pending.appendSlice(self.gpa, input[last + 1 ..]);
    }

    /// Turns the parser into the final mesh (the tail of
    /// fast_obj_read). Flushes any pending partial line and the pending
    /// object/group, then hands over every array as an exact length
    /// owned slice. The parser stays valid and needs deinit.
    pub fn finalize(self: *Parser) Error!Mesh {
        if (self.pending.items.len != 0) {
            try self.pending.append(self.gpa, '\n');
            try self.parseBuffer(self.pending.items.ptr, self.pending.items.ptr + self.pending.items.len);
            self.pending.clearRetainingCapacity();
        }

        try self.flushObject();
        try self.flushGroup();

        var mesh: Mesh = .{ .allocator = self.gpa };
        errdefer mesh.deinit();

        mesh.positions = try self.positions.toOwnedSlice(self.gpa);
        mesh.texcoords = try self.texcoords.toOwnedSlice(self.gpa);
        mesh.normals = try self.normals.toOwnedSlice(self.gpa);
        mesh.colors = try self.colors.toOwnedSlice(self.gpa);
        mesh.faceVertexCounts = try self.faceVertexCounts.toOwnedSlice(self.gpa);
        mesh.faceMaterials = try self.faceMaterials.toOwnedSlice(self.gpa);
        mesh.lineFlags = try self.lineFlags.toOwnedSlice(self.gpa);
        mesh.corners = try self.corners.toOwnedSlice(self.gpa);
        mesh.materials = try self.materials.toOwnedSlice(self.gpa);
        mesh.textures = try self.textures.toOwnedSlice(self.gpa);
        mesh.objects = try self.objects.toOwnedSlice(self.gpa);
        mesh.groups = try self.groups.toOwnedSlice(self.gpa);

        return mesh;
    }
};

// Public entry points

/// Parses one OBJ buffer into an owned mesh.
///
/// The buffer doesn't need a trailing newline, an unterminated trailing
/// line is copied before parsing. The mesh owns every array and string
/// it returns. Caller may free `objBytes` and every slice in `options`
/// as soon as the call returns.
pub fn parse(gpa: Allocator, objBytes: []const u8, options: Options) Error!Mesh {
    var parser = Parser.init(gpa, options);
    defer parser.deinit();

    try parser.parseSlice(objBytes);
    return parser.finalize();
}

/// Parses without a padded copy. The buffer must already end in `\n` (or
/// be empty). Returns `error.NotTerminated` otherwise.
pub fn parseTerminated(gpa: Allocator, objBytes: []const u8, options: Options) ParseError!Mesh {
    if (objBytes.len != 0 and objBytes[objBytes.len - 1] != '\n')
        return error.NotTerminated;

    var parser = Parser.init(gpa, options);
    defer parser.deinit();

    try parser.parseSlice(objBytes);
    return parser.finalize();
}

/// Owned result of `parseMtllibNames`.
pub const MtllibNames = struct {
    allocator: Allocator,
    items: [][]const u8 = &.{},

    pub fn deinit(self: *MtllibNames) void {
        for (self.items) |name| self.allocator.free(name);
        self.allocator.free(self.items);
        self.* = .{ .allocator = self.allocator };
    }
};

/// Scans an OBJ buffer for `mtllib` directives and returns the name on
/// each line, deduplicated and in order of appearance.
///
/// Trims leading and trailing whitespace from the whole rest of the line
/// and keeps interior spaces, exactly as `parse` reads the name
/// (fast_obj's `skip_name`). Skips empty directives.
///
/// This scan before the parse makes the workflow with two calls possible
/// when callers must load libraries from somewhere.
///
/// - Call `parseMtllibNames` to get the library names.
/// - Load each name and build the `MtlEntry` list.
/// - Call `parse` with `options.mtls`.
pub fn parseMtllibNames(gpa: Allocator, objBytes: []const u8) Allocator.Error!MtllibNames {
    var result: MtllibNames = .{ .allocator = gpa };
    errdefer result.deinit();

    var items: std.ArrayList([]const u8) = .empty;
    defer items.deinit(gpa);
    errdefer for (items.items) |name| gpa.free(name);

    var lines = std.mem.splitScalar(u8, objBytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, "mtllib")) continue;
        if (trimmed.len == 6 or !isWhitespace(trimmed[6])) continue;

        const rest = std.mem.trimStart(u8, trimmed[6..], " \t\r");
        const name = std.mem.trimEnd(u8, rest, " \t\r");
        if (name.len == 0) continue;

        var seen = false;
        for (items.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;

        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        try items.append(gpa, owned);
    }

    result.items = try items.toOwnedSlice(gpa);
    return result;
}

/// Result of `parseMtl`
pub const MaterialLibrary = struct {
    allocator: Allocator,
    materials: []Material = &.{},
    textures: []Texture = &.{},

    pub fn deinit(self: *MaterialLibrary) void {
        const gpa = self.allocator;

        types.freeMaterials(gpa, self.materials);
        types.freeTextures(gpa, self.textures);

        gpa.free(self.materials);
        gpa.free(self.textures);
        self.* = .{ .allocator = gpa };
    }
};

/// Parses a standalone .mtl buffer (tobj's `load_mtl_buf` model).
pub fn parseMtl(gpa: Allocator, mtlBytes: []const u8, base: []const u8) Allocator.Error!MaterialLibrary {
    var parser = Parser.init(gpa, .{ .base = base });
    defer parser.deinit();

    try mtl.readMtlLib(&parser, mtlBytes);

    var result: MaterialLibrary = .{ .allocator = gpa };
    errdefer result.deinit();
    result.materials = try parser.materials.toOwnedSlice(gpa);
    result.textures = try parser.textures.toOwnedSlice(gpa);

    return result;
}

// Tests

const testing = std.testing;

test "init starts with empty arrays and no dummy slots" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    try testing.expectEqual(@as(usize, 0), parser.positions.items.len);
    try testing.expectEqual(@as(usize, 0), parser.texcoords.items.len);
    try testing.expectEqual(@as(usize, 0), parser.normals.items.len);
    try testing.expectEqual(@as(usize, 0), parser.textures.items.len);
    try testing.expectEqual(@as(usize, 0), parser.corners.items.len);
    try testing.expectEqual(noIndex, parser.material);
}

test "parseVertex pushes one Vec3 and stops before the newline" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const line = "1.5 -2.5 3.5\n";
    const end = try parser.parseVertex(line.ptr);

    try testing.expectEqual(line.len - 1, @intFromPtr(end) - @intFromPtr(line.ptr));
    try testing.expectEqualSlices(
        Vec3,
        &.{.{ 1.5, -2.5, 3.5 }},
        parser.positions.items,
    );
    try testing.expectEqual(@as(usize, 0), parser.colors.items.len);
}

test "parseVertex pads and fills vertex colors" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseVertex("0.5 0.5 0.5 0.25 0.5 0.75\n".ptr); // colored
    _ = try parser.parseVertex("1.5 2.5 3.5\n".ptr); // plain
    _ = try parser.parseVertex("4.5 5.5 6.5 0.75 0.5 0.25\n".ptr); // colored

    try testing.expectEqual(@as(usize, 3), parser.positions.items.len);
    try testing.expectEqualSlices(
        Vec3,
        &.{
            .{ 0.25, 0.5, 0.75 }, // first vertex color
            .{ 1.0, 1.0, 1.0 }, // plain vertex padded white
            .{ 0.75, 0.5, 0.25 }, // third vertex color
        },
        parser.colors.items,
    );
}

test "parseTexcoord pushes one Vec2" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const line = "0.25 0.5\n";
    const end = try parser.parseTexcoord(line.ptr);

    try testing.expectEqual(line.len - 1, @intFromPtr(end) - @intFromPtr(line.ptr));
    try testing.expectEqualSlices(Vec2, &.{.{ 0.25, 0.5 }}, parser.texcoords.items);
}

test "parseNormal pushes one Vec3" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseNormal("0 1 0\n".ptr);

    try testing.expectEqualSlices(Vec3, &.{.{ 0.0, 1.0, 0.0 }}, parser.normals.items);
}

test "parseFace records vertex counts, material and face counters" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseFace("1 2 3\n".ptr, .face);

    try testing.expectEqualSlices(u32, &.{3}, parser.faceVertexCounts.items);
    // no material selected. faceMaterials stays empty
    try testing.expectEqual(@as(usize, 0), parser.faceMaterials.items.len);
    try testing.expectEqual(@as(usize, 0), parser.lineFlags.items.len);
    try testing.expectEqual(@as(usize, 3), parser.corners.items.len);
    try testing.expectEqual(@as(u32, 1), parser.group.entryCount);
    try testing.expectEqual(@as(u32, 1), parser.object.entryCount);
}

test "parseFace backfills faceMaterials when the first material appears" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    try testing.expectEqual(@as(usize, 0), parser.faceMaterials.items.len);

    parser.material = 7;
    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    try testing.expectEqualSlices(u32, &.{ noIndex, noIndex, 7 }, parser.faceMaterials.items);

    // later entries without a material get an aligned slot
    parser.material = noIndex;
    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    try testing.expectEqualSlices(u32, &.{ noIndex, noIndex, 7, noIndex }, parser.faceMaterials.items);
}

test "parseFace accepts every index form" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    // v, v/vt, v//vn, v/vt/vn. Corners start at 0 and absent attributes
    // are noIndex
    _ = try parser.parseFace("1 2/3 4//5 6/7/8\n".ptr, .face);

    try testing.expectEqualSlices(u32, &.{4}, parser.faceVertexCounts.items);
    try testing.expectEqual(@as(u32, 0), parser.corners.items[0].position);
    try testing.expectEqual(noIndex, parser.corners.items[0].texcoord);
    try testing.expectEqual(noIndex, parser.corners.items[0].normal);

    try testing.expectEqual(@as(u32, 1), parser.corners.items[1].position);
    try testing.expectEqual(@as(u32, 2), parser.corners.items[1].texcoord);
    try testing.expectEqual(noIndex, parser.corners.items[1].normal);

    try testing.expectEqual(@as(u32, 3), parser.corners.items[2].position);
    try testing.expectEqual(noIndex, parser.corners.items[2].texcoord);
    try testing.expectEqual(@as(u32, 4), parser.corners.items[2].normal);

    try testing.expectEqual(@as(u32, 5), parser.corners.items[3].position);
    try testing.expectEqual(@as(u32, 6), parser.corners.items[3].texcoord);
    try testing.expectEqual(@as(u32, 7), parser.corners.items[3].normal);
}

test "parseFace resolves negative corners relative to current counts" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseVertex("0.5 0.5 0.5\n".ptr);
    _ = try parser.parseVertex("1.5 2.5 3.5\n".ptr);
    _ = try parser.parseTexcoord("0.25 0.5\n".ptr);
    _ = try parser.parseTexcoord("0.75 0.25\n".ptr);
    _ = try parser.parseNormal("0 1 0\n".ptr);

    // counts are 2 positions, 2 texcoords, 1 normal
    _ = try parser.parseFace("-1/-1/-1 -2/-2/-3\n".ptr, .face);

    // -1 → last vertex (1), -2 → first (0)
    try testing.expectEqual(@as(u32, 1), parser.corners.items[0].position);
    try testing.expectEqual(@as(u32, 1), parser.corners.items[0].texcoord);
    try testing.expectEqual(@as(u32, 0), parser.corners.items[0].normal);

    try testing.expectEqual(@as(u32, 0), parser.corners.items[1].position);
    try testing.expectEqual(@as(u32, 0), parser.corners.items[1].texcoord);
    // overly negative normal wraps exactly like C's unsigned arithmetic
    try testing.expectEqual(@as(u32, std.math.maxInt(u32) - 1), parser.corners.items[1].normal);
}

test "parseFace aborts a line on a zero vertex index" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const line = "1 0 2\n";
    const end = try parser.parseFace(line.ptr, .face);

    // stopped right after consuming the '0'
    try testing.expectEqual(@as(usize, 3), @intFromPtr(end) - @intFromPtr(line.ptr));
    // the face rewinds the corner appended for vertex 1
    try testing.expectEqual(@as(usize, 0), parser.corners.items.len);
    // but the parser records no face and leaves the counters unchanged
    try testing.expectEqual(@as(usize, 0), parser.faceVertexCounts.items.len);
    try testing.expectEqual(@as(u32, 0), parser.group.entryCount);
    try testing.expectEqual(@as(u32, 0), parser.object.entryCount);
}

test "lineFlags stays aligned across mixed f and l directives" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseFace("1 2 3\n".ptr, .face); // f: no line info yet
    try testing.expectEqual(@as(usize, 0), parser.lineFlags.items.len);

    _ = try parser.parseFace("4 5 6\n".ptr, .line); // l: pads the missing f entry
    _ = try parser.parseFace("7 8 9\n".ptr, .face); // f: aligned, just appends 0

    try testing.expectEqualSlices(u32, &.{ 3, 3, 3 }, parser.faceVertexCounts.items);
    try testing.expectEqualSlices(bool, &.{ false, true, false }, parser.lineFlags.items);
}

test "flushObject keeps named objects with faces and drops empty ones" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseObject("o hero\n".ptr + 2);
    try testing.expectEqualStrings("hero", parser.object.name);

    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    try testing.expectEqual(@as(u32, 1), parser.object.entryCount);
    try testing.expectEqual(@as(u32, 1), parser.group.entryCount);

    _ = try parser.parseObject("o ghost\n".ptr + 2); // no faces: dropped
    _ = try parser.parseObject("o npc\n".ptr + 2);

    try testing.expectEqual(@as(usize, 1), parser.objects.items.len);
    try testing.expectEqualStrings("hero", parser.objects.items[0].name);
    try testing.expectEqual(@as(u32, 1), parser.objects.items[0].entryCount);
    try testing.expectEqual(@as(usize, 0), parser.objects.items[0].entryOffset);
    try testing.expectEqual(@as(usize, 0), parser.objects.items[0].indexOffset);

    // the pending object points past the flushed face
    try testing.expectEqualStrings("npc", parser.object.name);
    try testing.expectEqual(@as(usize, 1), parser.object.entryOffset);
    try testing.expectEqual(@as(usize, 3), parser.object.indexOffset);
}

test "flushGroup mirrors flushObject for g tags" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseGroup("g sky\n".ptr + 2);
    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    _ = try parser.parseGroup("g ground\n".ptr + 2);

    try testing.expectEqual(@as(usize, 1), parser.groups.items.len);
    try testing.expectEqualStrings("sky", parser.groups.items[0].name);
    try testing.expectEqual(@as(u32, 1), parser.groups.items[0].entryCount);
    try testing.expectEqual(@as(usize, 0), parser.groups.items[0].entryOffset);

    try testing.expectEqualStrings("ground", parser.group.name);
    try testing.expectEqual(@as(usize, 1), parser.group.entryOffset);
    try testing.expectEqual(@as(usize, 3), parser.group.indexOffset);

    // flushing groups doesn't touch the object's counters
    try testing.expectEqual(@as(u32, 1), parser.object.entryCount);
}

test "parseUsemtl creates fallback materials and deduplicates" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    _ = try parser.parseUsemtl(" hero\n".ptr);
    try testing.expectEqual(@as(usize, 1), parser.materials.items.len);
    try testing.expectEqualStrings("hero", parser.materials.items[0].name);
    try testing.expect(parser.materials.items[0].fallback);
    try testing.expectEqual(@as(u32, 0), parser.material);

    _ = try parser.parseUsemtl(" villain\n".ptr);
    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);
    try testing.expectEqual(@as(u32, 1), parser.material);

    // reusing a name reuses the material instead of duplicating it
    _ = try parser.parseUsemtl(" hero\n".ptr);
    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);
    try testing.expectEqual(@as(u32, 0), parser.material);

    // faces record the current material index
    _ = try parser.parseFace("1 2 3\n".ptr, .face);
    try testing.expectEqualSlices(u32, &.{0}, parser.faceMaterials.items);
}

test "parseBuffer dispatches every directive and skips junk" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const src =
        \\# comment
        \\v 1 2 3
        \\v 4 5 6 0.5 0.25 0.75
        \\vt 0 0
        \\vt 1 0
        \\vn 0 0 1
        \\o thing
        \\g grp
        \\usemtl missing
        \\f 1/1/1 2/2/1
        \\l 1 2
        \\vp 9 9 9
        \\f2 1 2
        \\f 3 3 3
        \\
    ; // note: the empty \\ line supplies the trailing newline that
    // parseBuffer requires (multiline literals don't end in one)
    const end = src.ptr + src.len;
    try parser.parseBuffer(src.ptr, end);

    // v, vt, vn parsed. vp line skipped. Trailing partial faces too.
    try testing.expectEqual(@as(usize, 2), parser.positions.items.len);
    try testing.expectEqual(@as(usize, 2), parser.texcoords.items.len);
    try testing.expectEqual(@as(usize, 1), parser.normals.items.len);

    // vertex colors. Pads the colorless first vertex white, then the
    // second vertex's own colors land after that padding
    try testing.expectEqual(@as(usize, 2), parser.colors.items.len);
    try testing.expectEqualSlices(Vec3, &.{ .{ 1.0, 1.0, 1.0 }, .{ 0.5, 0.25, 0.75 } }, parser.colors.items);

    // "f2 1 2" needs whitespace after f, like C. Not a face.
    try testing.expectEqualSlices(u32, &.{ 2, 2, 3 }, parser.faceVertexCounts.items);
    try testing.expectEqual(@as(usize, 7), parser.corners.items.len);

    // the l directive recorded line info and kept lineFlags aligned
    try testing.expectEqualSlices(bool, &.{ false, true, false }, parser.lineFlags.items);

    // one fallback material from usemtl. Object/group are pending and
    // only land in the arrays at flush time
    try testing.expectEqual(@as(usize, 1), parser.materials.items.len);
    try testing.expectEqual(@as(usize, 0), parser.objects.items.len);
    try testing.expectEqual(@as(u32, 3), parser.object.entryCount);
    try testing.expectEqual(@as(usize, 0), parser.groups.items.len);
    try testing.expectEqual(@as(u32, 3), parser.group.entryCount);
}

test "finalize builds an owned mesh and leaves the parser empty" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const src =
        \\v 0 0 0
        \\v 1 0 0
        \\v 0 1 0
        \\o tri
        \\g plane
        \\f 1 2 3
        \\
    ; // empty \\ supplies the required trailing newline
    try parser.parseBuffer(src.ptr, src.ptr + src.len);

    var mesh = try parser.finalize();
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 3), mesh.positions.len);
    try testing.expectEqual(@as(usize, 1), mesh.faceVertexCounts.len);
    try testing.expectEqual(@as(usize, 3), mesh.corners.len);
    try testing.expectEqual(@as(usize, 1), mesh.objects.len);
    try testing.expectEqual(@as(usize, 1), mesh.groups.len);
    try testing.expectEqual(@as(usize, 0), mesh.textures.len);

    // the parser's lists moved out and must not free the names twice
    try testing.expectEqual(@as(usize, 0), parser.objects.items.len);
    try testing.expectEqual(@as(usize, 0), parser.groups.items.len);
    try testing.expectEqual(@as(usize, 0), parser.positions.items.len);
}

test "finalize flushes a trailing named object and group" {
    var parser = Parser.init(testing.allocator, .{});
    defer parser.deinit();

    const src =
        \\v 0 0 0
        \\v 1 0 0
        \\v 0 1 0
        \\o tail
        \\g tailgroup
        \\f 1 2 3
        \\
    ; // empty \\ supplies the required trailing newline
    try parser.parseBuffer(src.ptr, src.ptr + src.len);

    var mesh = try parser.finalize();
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.objects.len);
    try testing.expectEqualStrings("tail", mesh.objects[0].name);
    try testing.expectEqual(@as(u32, 1), mesh.groups[0].entryCount);
}

// ---------------------------------------------------------------------------
// Entry point tests that take bytes
// ---------------------------------------------------------------------------

const lib_obj = "mtllib cube.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n";
const lib_mtl = "newmtl red\nKd 1 0 0\n";

/// `MtlLoader` for tests. Counts calls, optionally misses, and hands out
/// fixed contents.
const TestLoader = struct {
    calls: usize = 0,
    fail_all: bool = false,
    contents: []const u8 = "",

    fn load(ctx: *anyopaque, gpa: Allocator, joined: []const u8) Allocator.Error!?[]u8 {
        _ = joined;
        const self: *TestLoader = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.fail_all) return null;
        const bytes = try gpa.dupe(u8, self.contents);
        return bytes;
    }

    fn loader(self: *TestLoader) MtlLoader {
        return .{ .ctx = self, .loadFn = load };
    }
};

test "parse pads unterminated input and copies every kept string" {
    const gpa = testing.allocator;

    var src = std.ArrayList(u8).empty;
    defer src.deinit(gpa);
    // no trailing newline on purpose
    try src.appendSlice(gpa, "o hero\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl cloth\nf 1 2 3");

    var mesh = try parse(gpa, src.items, .{});
    defer mesh.deinit();

    // scribble over input. The mesh must not alias the caller's bytes
    @memset(src.items, 0xaa);

    try testing.expectEqual(@as(usize, 1), mesh.objects.len);
    try testing.expectEqualStrings("hero", mesh.objects[0].name);
    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("cloth", mesh.materials[0].name);
    try testing.expectEqual(@as(usize, 1), mesh.faceVertexCounts.len);
    try testing.expectEqual(@as(u32, 0), mesh.corners[0].position);
}

test "parse leaves faceMaterials empty until a material is used" {
    const gpa = testing.allocator;
    const src =
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "f 1 2 3\n" ++
        "usemtl red\nf 1 2 3\n";

    var mesh = try parse(gpa, src, .{});
    defer mesh.deinit();

    // parser backfills the first face with noIndex because it predates usemtl
    try testing.expectEqualSlices(u32, &.{ noIndex, 0 }, mesh.faceMaterials);
    try testing.expectEqual(noIndex, mesh.materialIndex(0));
    try testing.expectEqual(@as(u32, 0), mesh.materialIndex(1));

    var no_material = try parse(gpa, "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n", .{});
    defer no_material.deinit();
    try testing.expectEqual(@as(usize, 0), no_material.faceMaterials.len);
    try testing.expectEqual(noIndex, no_material.materialIndex(0));
}

test "parse matches mtllib entries by joined path and by basename" {
    const gpa = testing.allocator;

    // exact joined path wins even if the base path is unusual
    {
        const entries = [_]MtlEntry{.{ .name = "some/dir/cube.mtl", .bytes = lib_mtl }};
        var mesh = try parse(gpa, lib_obj, .{ .base = "some/dir/", .mtls = &entries });
        defer mesh.deinit();

        try testing.expectEqual(@as(usize, 1), mesh.materials.len);
        try testing.expect(!mesh.materials[0].fallback);
        try testing.expectEqualStrings("red", mesh.materials[0].name);
        try testing.expectEqual(@as(u32, 0), mesh.faceMaterials[0]);
    }

    // an entry with only a basename matches a reference with the base joined
    {
        const entries = [_]MtlEntry{.{ .name = "cube.mtl", .bytes = lib_mtl }};
        var mesh = try parse(gpa, lib_obj, .{ .base = "some/where/", .mtls = &entries });
        defer mesh.deinit();

        try testing.expectEqual(@as(usize, 1), mesh.materials.len);
        try testing.expect(!mesh.materials[0].fallback);
    }
}

test "parse matches mtllib names across separator flavors" {
    const gpa = testing.allocator;
    const src = "mtllib textures\\cube.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n";

    // backslash in the OBJ, forward slash in the entry
    {
        const entries = [_]MtlEntry{.{ .name = "textures/cube.mtl", .bytes = lib_mtl }};
        var mesh = try parse(gpa, src, .{ .mtls = &entries });
        defer mesh.deinit();

        try testing.expectEqual(@as(usize, 1), mesh.materials.len);
        try testing.expect(!mesh.materials[0].fallback);
        try testing.expectEqualStrings("red", mesh.materials[0].name);
    }

    // forward slash in the OBJ, backslash in the entry
    {
        const entries = [_]MtlEntry{.{ .name = "textures\\cube.mtl", .bytes = lib_mtl }};
        var mesh = try parse(gpa, lib_obj, .{ .mtls = &entries });
        defer mesh.deinit();

        try testing.expectEqual(@as(usize, 1), mesh.materials.len);
        try testing.expect(!mesh.materials[0].fallback);
    }
}

test "parse skips or fails on unresolved mtllib" {
    const gpa = testing.allocator;

    var mesh = try parse(gpa, lib_obj, .{});
    defer mesh.deinit();

    // usemtl red became a fallback, like fast_obj when the file is missing
    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expect(mesh.materials[0].fallback);

    try testing.expectError(error.MissingMtl, parse(gpa, lib_obj, .{ .missingMtl = .fail }));
}

test "parse singleMtl parses every mtllib reference regardless of name" {
    const gpa = testing.allocator;
    const src = "mtllib whatever.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n";

    var mesh = try parse(gpa, src, .{ .singleMtl = lib_mtl });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expect(!mesh.materials[0].fallback);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
}

test "parse parses a repeated mtllib entry only once" {
    const gpa = testing.allocator;
    const src = "mtllib cube.mtl\n" ++
        "mtllib cube.mtl\n" ++
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "usemtl red\nf 1 2 3\n";
    const entries = [_]MtlEntry{.{ .name = "cube.mtl", .bytes = lib_mtl }};

    var mesh = try parse(gpa, src, .{ .mtls = &entries });
    defer mesh.deinit();

    // fast_obj would append "red" twice. Dedupe keeps one entry
    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
    try testing.expectEqualSlices(u32, &.{0}, mesh.faceMaterials);
}

test "parse singleMtl is applied on the first mtllib directive only" {
    const gpa = testing.allocator;
    const src = "mtllib one.mtl\n" ++
        "mtllib two.mtl\n" ++
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "usemtl red\nf 1 2 3\n";

    var mesh = try parse(gpa, src, .{ .singleMtl = lib_mtl });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "parse still loads distinct libraries referenced by several mtllib lines" {
    const gpa = testing.allocator;
    const src = "mtllib a.mtl\n" ++
        "mtllib b.mtl\n" ++
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "usemtl red\nf 1 2 3\nusemtl blue\nf 1 2 3\n";
    const entries = [_]MtlEntry{
        .{ .name = "a.mtl", .bytes = "newmtl red\nKd 1 0 0\n" },
        .{ .name = "b.mtl", .bytes = "newmtl blue\nKd 0 0 1\n" },
    };

    var mesh = try parse(gpa, src, .{ .mtls = &entries });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 2), mesh.materials.len);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
    try testing.expectEqualStrings("blue", mesh.materials[1].name);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, mesh.faceMaterials);
}

test "parse loads mtllib through the loader once per name" {
    const gpa = testing.allocator;
    const src = "mtllib cube.mtl\n" ++
        "mtllib cube.mtl\n" ++
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "usemtl red\nf 1 2 3\n";

    var test_loader: TestLoader = .{ .contents = lib_mtl };
    var mesh = try parse(gpa, src, .{ .mtlLoader = test_loader.loader() });
    defer mesh.deinit();

    // Second directive reuses the loaded library.
    try testing.expectEqual(@as(usize, 1), test_loader.calls);
    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "parse applies missingMtl to a loader miss" {
    const gpa = testing.allocator;

    var skipping: TestLoader = .{ .fail_all = true };
    var mesh = try parse(gpa, lib_obj, .{ .mtlLoader = skipping.loader() });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), skipping.calls);
    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expect(mesh.materials[0].fallback);

    var failing: TestLoader = .{ .fail_all = true };
    try testing.expectError(error.MissingMtl, parse(gpa, lib_obj, .{
        .missingMtl = .fail,
        .mtlLoader = failing.loader(),
    }));
    try testing.expectEqual(@as(usize, 1), failing.calls);
}

test "parse does not retry a loader miss for a repeated name" {
    const gpa = testing.allocator;
    const src = "mtllib gone.mtl\n" ++
        "mtllib gone.mtl\n" ++
        "v 1 2 3\nf 1 1 1\n";

    var test_loader: TestLoader = .{ .fail_all = true };
    var mesh = try parse(gpa, src, .{ .mtlLoader = test_loader.loader() });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), test_loader.calls);
    try testing.expectEqual(@as(usize, 0), mesh.materials.len);
}

test "caller mtls and singleMtl win over the loader" {
    const gpa = testing.allocator;

    var by_entries: TestLoader = .{ .fail_all = true };
    const entries = [_]MtlEntry{.{ .name = "cube.mtl", .bytes = lib_mtl }};
    var from_entries = try parse(gpa, lib_obj, .{
        .mtls = &entries,
        .mtlLoader = by_entries.loader(),
    });
    defer from_entries.deinit();

    try testing.expectEqual(@as(usize, 0), by_entries.calls);
    try testing.expectEqualStrings("red", from_entries.materials[0].name);

    var by_single: TestLoader = .{ .fail_all = true };
    var from_single = try parse(gpa, lib_obj, .{
        .singleMtl = lib_mtl,
        .mtlLoader = by_single.loader(),
    });
    defer from_single.deinit();

    try testing.expectEqual(@as(usize, 0), by_single.calls);
    try testing.expectEqualStrings("red", from_single.materials[0].name);
}

test "parseMtllibNames finds, dedups and keeps directive order" {
    const gpa = testing.allocator;
    const src = "mtllib a.mtl\n" ++
        "  mtllib b.mtl\n" ++
        "mtllib a.mtl\n" ++ // duplicate
        "\tmtllib c.mtl\r\n" ++ // indented + CRLF
        "mtllibx nope.mtl\n" ++ // not the directive
        "mtllib d.mtl extra.mtl\n" ++ // whole rest of line, like the parser
        "mtllib   spaced name.mtl   \n" ++ // interior spaces kept, outer trimmed
        "mtllib\n" ++ // no name
        "v 0 0 0\n";

    var names = try parseMtllibNames(gpa, src);
    defer names.deinit();

    try testing.expectEqual(@as(usize, 5), names.items.len);
    try testing.expectEqualStrings("a.mtl", names.items[0]);
    try testing.expectEqualStrings("b.mtl", names.items[1]);
    try testing.expectEqualStrings("c.mtl", names.items[2]);
    try testing.expectEqualStrings("d.mtl extra.mtl", names.items[3]);
    try testing.expectEqualStrings("spaced name.mtl", names.items[4]);
}

test "parse matches a spaced mtllib name" {
    const gpa = testing.allocator;
    const src = "mtllib my cube.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n";
    const entries = [_]MtlEntry{.{ .name = "my cube.mtl", .bytes = lib_mtl }};

    var mesh = try parse(gpa, src, .{ .mtls = &entries });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("red", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "parseMtl returns owned materials and texture paths" {
    const gpa = testing.allocator;

    const src =
        \\newmtl wood
        \\Kd 0.6 0.4 0.2
        \\map_Kd tex/wood.png
    ;
    var parsed = try parseMtl(gpa, src, "assets/");
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 1), parsed.materials.len);
    try testing.expectEqualStrings("wood", parsed.materials[0].name);
    try testing.expectEqual(@as(u32, 0), parsed.materials[0].mapDiffuse);

    // texture indices start at 0, exactly like the mesh's texture array
    try testing.expectEqual(@as(usize, 1), parsed.textures.len);
    const expected_path = try std.fmt.allocPrint(
        gpa,
        "assets{c}tex{c}wood.png",
        .{ lex.separator, lex.separator },
    );
    defer gpa.free(expected_path);
    try testing.expectEqualStrings(expected_path, parsed.textures[0].path);
}

test "parse handles input spanning several read buffers" {
    const gpa = testing.allocator;

    var src = std.ArrayList(u8).empty;
    defer src.deinit(gpa);

    // Spans fast_obj's 64 KiB read chunks. A chunked reader must not split
    // values across a chunk boundary.
    try src.appendSlice(gpa, "v 0 0 0\n");
    for (0..5999) |_| {
        try src.appendSlice(gpa, "v 1.5 2.5 3.5\n");
    }
    try src.appendSlice(gpa, "f -1 -2 -3\n");

    var mesh = try parse(gpa, src.items, .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 6000), mesh.positions.len);
    try testing.expectEqual(@as(usize, 1), mesh.faceVertexCounts.len);
    try testing.expectEqual(@as(usize, 3), mesh.corners.len);
    try testing.expectEqual(@as(u32, 5999), mesh.corners[0].position);
    try testing.expectEqual(@as(u32, 5998), mesh.corners[1].position);
    try testing.expectEqual(@as(u32, 5997), mesh.corners[2].position);
}

// ---------------------------------------------------------------------------
// Allocation failure tests
// ---------------------------------------------------------------------------

/// Allocator wrapper that refuses resize/remap in place. Needed for
/// `checkAllAllocationFailures`. The testing allocator's bucket layout
/// lets some shrink/remap calls succeed depending on heap addresses. The
/// allocation sequence (and therefore the fail index reached) can vary
/// between runs. Forcing every reallocation through alloc+copy+free
/// makes the sequence deterministic without weakening the cleanup test.
const NoRemapAllocator = struct {
    child: Allocator,

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *NoRemapAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *NoRemapAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }

    fn allocator(self: *NoRemapAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
};

fn oomParse(allocator: Allocator, src: []const u8, options: Options) !void {
    var mesh = try parse(allocator, src, options);
    defer mesh.deinit();

    try testing.expect(mesh.faceVertexCounts.len > 0);
    try testing.expect(mesh.faceMaterials.len == 0 or
        mesh.faceMaterials.len == mesh.faceVertexCounts.len);
}

fn oomParseMtl(allocator: Allocator, src: []const u8) !void {
    var parsed = try parseMtl(allocator, src, "assets/");
    defer parsed.deinit();

    try testing.expect(parsed.materials.len > 0);
    try testing.expect(parsed.textures.len > 0);
}

fn oomMtllibNames(allocator: Allocator, src: []const u8) !void {
    var names = try parseMtllibNames(allocator, src);
    defer names.deinit();

    try testing.expect(names.items.len > 0);
}

const oom_obj =
    \\mtllib lib.mtl
    \\o mesh
    \\g grp
    \\v 0 0 0
    \\v 1 0 0
    \\v 0 1 0 0.5 0.25 0.75
    \\vt 0 0
    \\vn 0 0 1
    \\usemtl red
    \\f 1/1/1 2/1/1 3/1/1
    \\
;
const oom_mtl = "newmtl red\nKd 1 0 0\nmap_Kd tex/red.png\n";

test "parse cleans up after an allocation failure at every point" {
    const entries = [_]MtlEntry{.{ .name = "lib.mtl", .bytes = oom_mtl }};
    var no_remap = NoRemapAllocator{ .child = testing.allocator };

    // Parsing in place (trailing newline) and padding a copy (no trailing
    // newline) exercise different allocation sequences.
    try testing.checkAllAllocationFailures(
        no_remap.allocator(),
        oomParse,
        .{ oom_obj, Options{ .mtls = &entries } },
    );
    try testing.checkAllAllocationFailures(
        no_remap.allocator(),
        oomParse,
        .{ "v 1 2 3\nusemtl missing\nf 1 1 1", Options{} },
    );

    // singleMtl has its own path through the loader.
    try testing.checkAllAllocationFailures(
        no_remap.allocator(),
        oomParse,
        .{ "mtllib a.mtl\nmtllib b.mtl\nv 1 2 3\nusemtl red\nf 1 1 1\n", Options{ .singleMtl = oom_mtl } },
    );

    // The path that skips attributes allocates the same arrays (minus the
    // skipped ones) and must clean up the same way.
    try testing.checkAllAllocationFailures(
        no_remap.allocator(),
        oomParse,
        .{ attrs_obj, Options{ .attributes = .positions_only } },
    );

    // Libraries loaded during the scan allocate their name and bytes
    // from the same allocator.
    try testing.checkAllAllocationFailures(no_remap.allocator(), oomParseLoader, .{});
}

fn oomParseLoader(allocator: Allocator) !void {
    var test_loader: TestLoader = .{ .contents = lib_mtl };
    var mesh = try parse(allocator, lib_obj, .{ .mtlLoader = test_loader.loader() });
    defer mesh.deinit();

    try testing.expect(mesh.materials.len == 1);
}

test "parseMtl cleans up after an allocation failure at every point" {
    var no_remap = NoRemapAllocator{ .child = testing.allocator };
    try testing.checkAllAllocationFailures(no_remap.allocator(), oomParseMtl, .{oom_mtl});
}

test "parseMtllibNames cleans up after an allocation failure at every point" {
    var no_remap = NoRemapAllocator{ .child = testing.allocator };
    const src = "mtllib a.mtl\nmtllib spaced name.mtl\nmtllib a.mtl\n";
    try testing.checkAllAllocationFailures(no_remap.allocator(), oomMtllibNames, .{src});
}

const attrs_obj =
    \\vt 0.5 0.5
    \\vt 1 0.5
    \\vn 0 0 1
    \\v 0 0 0 1 0 0
    \\v 1 0 0 1 0 0
    \\v 0 1 0 1 0 0
    \\f 1/1/1 2/2/1 3/1/1
    \\f -1/-1/-1 -2/-2/-2 -3/-3/-3
    \\l 1/1 2/2
    \\
;

test "positions_only drops vt/vn and leaves noIndex corners" {
    var mesh = try parse(testing.allocator, attrs_obj, .{ .attributes = .positions_only });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 0), mesh.texcoords.len);
    try testing.expectEqual(@as(usize, 0), mesh.normals.len);

    // Leaves positions and vertex colors untouched.
    try testing.expectEqual(@as(usize, 3), mesh.positions.len);
    try testing.expectEqual(@as(usize, 3), mesh.colors.len);
    try testing.expectEqualSlices(u32, &.{ 3, 3, 2 }, mesh.faceVertexCounts);
    try testing.expectEqualSlices(bool, &.{ false, false, true }, mesh.lineFlags);

    // Neither the positive nor the negative index forms leak an index.
    try testing.expectEqual(@as(usize, 8), mesh.corners.len);
    for (mesh.corners) |corner| {
        try testing.expectEqual(noIndex, corner.texcoord);
        try testing.expectEqual(noIndex, corner.normal);
    }

    // `noIndex` against empty attribute arrays is valid.
    try mesh.validate();
}

test "attributes default is all and matches explicit all" {
    var by_default = try parse(testing.allocator, attrs_obj, .{});
    defer by_default.deinit();

    var explicit = try parse(testing.allocator, attrs_obj, .{ .attributes = .all });
    defer explicit.deinit();

    try testing.expectEqualSlices(Vec2, by_default.texcoords, explicit.texcoords);
    try testing.expectEqualSlices(Vec3, by_default.normals, explicit.normals);
    for (by_default.corners, explicit.corners) |a, b| {
        try testing.expectEqual(a.position, b.position);
        try testing.expectEqual(a.texcoord, b.texcoord);
        try testing.expectEqual(a.normal, b.normal);
    }

    try testing.expectEqual(@as(usize, 2), explicit.texcoords.len);
    try testing.expectEqual(@as(usize, 1), explicit.normals.len);
    try testing.expectEqual(@as(u32, 0), explicit.corners[0].texcoord);
}

test "positions_only works on the zero-copy entry point" {
    var mesh = try parseTerminated(
        testing.allocator,
        attrs_obj,
        .{ .attributes = .positions_only },
    );
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 0), mesh.texcoords.len);
    try testing.expectEqual(@as(usize, 0), mesh.normals.len);
    try testing.expectEqual(@as(usize, 8), mesh.corners.len);
    try mesh.validate();
}
