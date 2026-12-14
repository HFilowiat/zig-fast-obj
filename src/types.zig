// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
// Type definitions derived from fast_obj Version 1.3, MIT License,
// Copyright (c) 2018-2021 Richard Knight (full text in root.zig).

const std = @import("std");

pub const Vec2 = [2]f32;

pub const Vec3 = [3]f32;

/// Sentinel for "attribute not present"
pub const noIndex: u32 = std.math.maxInt(u32);

pub const Texture = struct {
    /// Texture name from the .mtl file. If empty then it's unnamed.
    name: []const u8 = "",
    /// Resolved path to the texture. If empty then it's unresolved.
    path: []const u8 = "",
};

/// Parameter defaults match fast_obj's mtl_default(). Map slots use
/// `noIndex`, where C uses 0.
pub const Material = struct {
    name: []const u8 = "",

    // Parameters

    /// MTL Ka
    ambient: Vec3 = .{ 0.0, 0.0, 0.0 },
    /// MTL Kd
    diffuse: Vec3 = .{ 1.0, 1.0, 1.0 },
    /// MTL Ks
    specular: Vec3 = .{ 0.0, 0.0, 0.0 },
    /// MTL Ke
    emission: Vec3 = .{ 0.0, 0.0, 0.0 },
    /// MTL Kt
    transmittance: Vec3 = .{ 0.0, 0.0, 0.0 },
    /// MTL Ns
    shininess: f32 = 1.0,
    /// MTL Ni
    refraction: f32 = 1.0,
    /// MTL Tf
    transmissionFilter: Vec3 = .{ 1.0, 1.0, 1.0 },
    /// MTL d (dissolve / alpha)
    alpha: f32 = 1.0,
    /// MTL illum
    illumination: u32 = 1,

    /// Set for materials that don't come from the associated mtllib.
    fallback: bool = false,

    // Texture map indices into Mesh.textures, or noIndex.

    /// MTL map_Ka
    mapAmbient: u32 = noIndex,
    /// MTL map_Kd
    mapDiffuse: u32 = noIndex,
    /// MTL map_Ks
    mapSpecular: u32 = noIndex,
    /// MTL map_Ke
    mapEmission: u32 = noIndex,
    /// MTL map_Kt
    mapTransmittance: u32 = noIndex,
    /// MTL map_Ns
    mapShininess: u32 = noIndex,
    /// MTL map_Ni
    mapRefraction: u32 = noIndex,
    /// MTL map_d
    mapAlpha: u32 = noIndex,
    /// MTL map_bump / bump
    mapBump: u32 = noIndex,
};

pub const Index = struct {
    /// Index into `Mesh.positions`, starting at 0. A face corner without
    /// one invalidates the whole `f`/`l` entry, and the parser drops the
    /// corners already read for it (see `Parser.parseFace`).
    position: u32,
    /// Index into `Mesh.texcoords`, starting at 0, or `noIndex`.
    texcoord: u32 = noIndex,
    /// Index into `Mesh.normals`, starting at 0, or `noIndex`.
    normal: u32 = noIndex,
};

pub const Group = struct {
    /// Group/object name.
    name: []const u8 = "",
    /// First face/line entry in the mesh's arrays with one element per entry.
    entryOffset: usize = 0,
    /// Number of face/line entries in this group/object.
    entryCount: usize = 0,
    /// First corner in the mesh's `corners` array.
    indexOffset: usize = 0,
};

/// Frees the owned name of every group (`""` means absent).
pub fn freeGroups(gpa: std.mem.Allocator, groups: []Group) void {
    for (groups) |*group| {
        if (group.name.len != 0) gpa.free(group.name);
    }
}

/// Frees the owned name of every material (`""` means absent).
pub fn freeMaterials(gpa: std.mem.Allocator, materials: []Material) void {
    for (materials) |*material| {
        if (material.name.len != 0) gpa.free(material.name);
    }
}

/// Frees the owned name/path of every texture (`""` means absent).
pub fn freeTextures(gpa: std.mem.Allocator, textures: []Texture) void {
    for (textures) |*texture| {
        if (texture.name.len != 0) gpa.free(texture.name);
        if (texture.path.len != 0) gpa.free(texture.path);
    }
}

pub const Mesh = struct {
    /// Allocator that owns every array and string (see deinit).
    allocator: std.mem.Allocator,

    // Vertex data
    positions: []Vec3 = &.{},
    texcoords: []Vec2 = &.{},
    normals: []Vec3 = &.{},
    colors: []Vec3 = &.{},

    // Per entry data. One element for each `f` or `l` entry
    faceVertexCounts: []u32 = &.{},
    /// One material index per entry (`noIndex` for none), or empty when
    /// no entry ever used a material. Use `materialIndex` for lookups.
    faceMaterials: []u32 = &.{},
    lineFlags: []bool = &.{},

    // Corner data. One element for each face/line corner
    corners: []Index = &.{},

    // Materials
    materials: []Material = &.{},

    // Texture maps
    textures: []Texture = &.{},

    // Mesh objects ('o' tag in .obj file)
    objects: []Group = &.{},

    // Mesh groups ('g' tag in .obj file)
    groups: []Group = &.{},

    /// Frees every owned string and array.
    pub fn deinit(self: *Mesh) void {
        const gpa = self.allocator;

        freeGroups(gpa, self.objects);
        freeGroups(gpa, self.groups);
        freeMaterials(gpa, self.materials);
        freeTextures(gpa, self.textures);

        gpa.free(self.positions);
        gpa.free(self.texcoords);
        gpa.free(self.normals);
        gpa.free(self.colors);
        gpa.free(self.faceVertexCounts);
        gpa.free(self.faceMaterials);
        gpa.free(self.lineFlags);
        gpa.free(self.corners);
        gpa.free(self.materials);
        gpa.free(self.textures);
        gpa.free(self.objects);
        gpa.free(self.groups);

        self.* = .{ .allocator = gpa };
    }

    /// Errors for the structural checks
    pub const StructureError = error{
        MisalignedFaces,
        MisalignedLines,
        MisalignedColors,
        IndexCountMismatch,
    };

    /// Errors for `validate` and index range checks.
    pub const ValidationError = StructureError || error{
        InvalidPosition,
        InvalidTexcoord,
        InvalidNormal,
        InvalidMaterial,
    };

    pub fn validateStructure(self: *const Mesh) StructureError!void {
        // An empty faceMaterials slice means "no entry has a material".
        if (self.faceMaterials.len != 0 and self.faceMaterials.len != self.faceVertexCounts.len)
            return error.MisalignedFaces;
        if (self.lineFlags.len != 0 and self.lineFlags.len != self.faceVertexCounts.len)
            return error.MisalignedLines;
        if (self.colors.len != 0 and self.colors.len != self.positions.len)
            return error.MisalignedColors;

        var total: usize = 0;
        for (self.faceVertexCounts) |n| total += @as(usize, n);
        if (total != self.corners.len) return error.IndexCountMismatch;
    }

    /// Checks `validateStructure` plus every index against the array it
    /// refers to. Callers opt in to this O(n) pass. The parser doesn't
    /// validate indices for speed.
    ///
    /// Optional indices use the `noIndex` sentinel, which is
    /// `maxInt(u32)`. That lets "is it the sentinel?" and "is it in
    /// range?" use these tests.
    ///
    ///     valid values are [0, bound) and noIndex
    ///     index -% bound < noIndex -% bound    out of range
    pub fn validate(self: *const Mesh) ValidationError!void {
        try self.validateStructure();

        const tex_bound: u32 = @intCast(@min(self.texcoords.len, @as(usize, noIndex)));
        const tex_limit = noIndex -% tex_bound;
        const norm_bound: u32 = @intCast(@min(self.normals.len, @as(usize, noIndex)));
        const norm_limit = noIndex -% norm_bound;

        for (self.corners) |corner| {
            if (@as(usize, corner.position) >= self.positions.len)
                return error.InvalidPosition;
            if (corner.texcoord -% tex_bound < tex_limit)
                return error.InvalidTexcoord;
            if (corner.normal -% norm_bound < norm_limit)
                return error.InvalidNormal;
        }

        const mat_bound: u32 = @intCast(@min(self.materials.len, @as(usize, noIndex)));
        const mat_limit = noIndex -% mat_bound;

        for (self.faceMaterials) |m| {
            if (m -% mat_bound < mat_limit) return error.InvalidMaterial;
        }
    }

    /// Material index for entry `i`, or `noIndex` when the entry has no
    /// material. `faceMaterials` is empty when no entry uses one.
    pub fn materialIndex(self: *const Mesh, entry: usize) u32 {
        std.debug.assert(entry < self.faceVertexCounts.len);
        if (self.faceMaterials.len == 0) return noIndex;
        return self.faceMaterials[entry];
    }

    pub const Triangle = [3]Index;

    /// A triangle plus the `f`/`l` entry it came from. Callers that need
    /// the material (or the surrounding group/object) can get it without
    /// walking `faceVertexCounts` and `corners` again.
    pub const TriangleWithEntry = struct {
        corners: Triangle,
        /// Index into `faceVertexCounts` and `faceMaterials`. Pass it to
        /// `materialIndex`.
        entry: usize,
    };

    /// Triangulates each face as a fan on the fly. Assumes convex polygons
    /// and preserves the source winding.
    /// Skips `l` entries (true in `lineFlags`) and faces with fewer than
    /// three corners.
    pub const TriangleEntryIterator = struct {
        mesh: *const Mesh,
        face: usize = 0,
        corner: usize = 0,
        start: usize = 0,

        pub fn next(self: *TriangleEntryIterator) ?TriangleWithEntry {
            while (self.face < self.mesh.faceVertexCounts.len) {
                const n: usize = self.mesh.faceVertexCounts[self.face];
                const is_line = self.face < self.mesh.lineFlags.len and
                    self.mesh.lineFlags[self.face];

                if (!is_line and self.corner + 2 < n) {
                    const base = self.start;
                    const tri: Triangle = .{
                        self.mesh.corners[base],
                        self.mesh.corners[base + self.corner + 1],
                        self.mesh.corners[base + self.corner + 2],
                    };
                    self.corner += 1;
                    return .{ .corners = tri, .entry = self.face };
                }
                self.start += n;
                self.face += 1;
                self.corner = 0;
            }
            return null;
        }
    };

    /// `triangles()` with the source entry attached. Same rules. Skips `l`
    /// entries and faces with fewer than three corners, convex polygons
    /// only.
    pub fn trianglesWithEntry(self: *const Mesh) TriangleEntryIterator {
        return .{ .mesh = self };
    }

    /// Same triangles, without the source entry.
    pub const TriangleIterator = struct {
        inner: TriangleEntryIterator,

        pub fn next(self: *TriangleIterator) ?Triangle {
            const item = self.inner.next() orelse return null;
            return item.corners;
        }
    };

    pub fn triangles(self: *const Mesh) TriangleIterator {
        return .{ .inner = .{ .mesh = self } };
    }
};

test "Vec2 and Vec3 are float arrays" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Vec2));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(Vec3));
}

test "Material defaults match mtl_default()" {
    const m = Material{};
    const eql = std.meta.eql;

    try std.testing.expect(eql(m.ambient, [_]f32{ 0, 0, 0 }));
    try std.testing.expect(eql(m.diffuse, [_]f32{ 1, 1, 1 }));
    try std.testing.expect(eql(m.specular, [_]f32{ 0, 0, 0 }));
    try std.testing.expect(eql(m.emission, [_]f32{ 0, 0, 0 }));
    try std.testing.expect(eql(m.transmittance, [_]f32{ 0, 0, 0 }));
    try std.testing.expectEqual(@as(f32, 1.0), m.shininess);
    try std.testing.expectEqual(@as(f32, 1.0), m.refraction);
    try std.testing.expect(eql(m.transmissionFilter, [_]f32{ 1, 1, 1 }));
    try std.testing.expectEqual(@as(f32, 1.0), m.alpha);
    try std.testing.expectEqual(@as(u32, 1), m.illumination);
    try std.testing.expect(!m.fallback);
    try std.testing.expectEqual(noIndex, m.mapAmbient);
    try std.testing.expectEqual(noIndex, m.mapDiffuse);
    try std.testing.expectEqual(noIndex, m.mapBump);
    try std.testing.expectEqual(@as(usize, 0), m.name.len);
}

test "Mesh deinit on an empty mesh doesn't leak" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    mesh.deinit();
    try std.testing.expectEqual(@as(usize, 0), mesh.positions.len);
    try std.testing.expectEqual(@as(usize, 0), mesh.corners.len);
}

test "triangles fan-triangulates each face" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    mesh.corners = try mesh.allocator.dupe(Index, &.{
        .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 }, .{ .position = 3 },
        .{ .position = 4 }, .{ .position = 5 }, .{ .position = 6 },
    });
    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{ 4, 3 });
    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{ noIndex, noIndex });

    var it = mesh.triangles();
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 } },
        it.next().?,
    );
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 2 }, .{ .position = 3 } },
        it.next().?,
    );
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 4 }, .{ .position = 5 }, .{ .position = 6 } },
        it.next().?,
    );
    try std.testing.expectEqual(@as(?Mesh.Triangle, null), it.next());
}

test "triangles skips line entries even when they have three or more corners" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    // face (4 corners), polyline with 3 points, face (3 corners)
    mesh.corners = try mesh.allocator.dupe(Index, &.{
        .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 }, .{ .position = 3 },
        .{ .position = 4 }, .{ .position = 5 }, .{ .position = 6 }, .{ .position = 7 },
        .{ .position = 8 }, .{ .position = 9 },
    });
    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{ 4, 3, 3 });
    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{ noIndex, noIndex, noIndex });
    mesh.lineFlags = try mesh.allocator.dupe(bool, &.{ false, true, false });

    var it = mesh.triangles();
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 } },
        it.next().?,
    );
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 2 }, .{ .position = 3 } },
        it.next().?,
    );
    // skips the polyline's corners, and the third face starts at 7
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 7 }, .{ .position = 8 }, .{ .position = 9 } },
        it.next().?,
    );
    try std.testing.expectEqual(@as(?Mesh.Triangle, null), it.next());
}

test "trianglesWithEntry reports the source entry for every triangle" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    // face entries 0 (quad) and 2 (triangle), with a polyline at entry 1
    mesh.corners = try mesh.allocator.dupe(Index, &.{
        .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 }, .{ .position = 3 },
        .{ .position = 4 }, .{ .position = 5 }, .{ .position = 6 }, .{ .position = 7 },
        .{ .position = 8 },
    });
    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{ 4, 2, 3 });
    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{ 0, noIndex, 1 });
    mesh.lineFlags = try mesh.allocator.dupe(bool, &.{ false, true, false });

    var it = mesh.trianglesWithEntry();

    // both fan triangles of the quad point at entry 0
    const first = it.next().?;
    try std.testing.expectEqual(@as(usize, 0), first.entry);
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 } },
        first.corners,
    );

    const second = it.next().?;
    try std.testing.expectEqual(@as(usize, 0), second.entry);
    try std.testing.expectEqual(
        Mesh.Triangle{ .{ .position = 0 }, .{ .position = 2 }, .{ .position = 3 } },
        second.corners,
    );

    // skips the polyline, and the last face keeps its own entry
    const third = it.next().?;
    try std.testing.expectEqual(@as(usize, 2), third.entry);
    try std.testing.expectEqual(@as(u32, 1), mesh.materialIndex(third.entry));
    try std.testing.expectEqual(@as(?Mesh.TriangleWithEntry, null), it.next());
}

test "materialIndex handles an empty faceMaterials slice" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{ 3, 3 });
    mesh.corners = try mesh.allocator.dupe(Index, &.{
        .{ .position = 0 }, .{ .position = 1 }, .{ .position = 2 },
        .{ .position = 3 }, .{ .position = 4 }, .{ .position = 5 },
    });

    try mesh.validateStructure();
    try std.testing.expectEqual(noIndex, mesh.materialIndex(0));
    try std.testing.expectEqual(noIndex, mesh.materialIndex(1));

    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{ noIndex, 2 });
    try mesh.validateStructure();
    try std.testing.expectEqual(noIndex, mesh.materialIndex(0));
    try std.testing.expectEqual(@as(u32, 2), mesh.materialIndex(1));
}

test "validate accepts in-range indices, rejects out-of-range" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    mesh.positions = try mesh.allocator.dupe(Vec3, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } });
    mesh.texcoords = try mesh.allocator.dupe(Vec2, &.{.{ 0, 0 }});
    mesh.normals = try mesh.allocator.dupe(Vec3, &.{.{ 0, 0, 1 }});
    mesh.materials = try mesh.allocator.dupe(Material, &.{.{}});
    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{2});
    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{0});
    mesh.corners = try mesh.allocator.dupe(Index, &.{
        .{ .position = 0, .texcoord = 0, .normal = 0 },
        .{ .position = 1, .texcoord = noIndex, .normal = noIndex },
    });
    try mesh.validate();

    mesh.corners[0].position = noIndex;
    try std.testing.expectError(error.InvalidPosition, mesh.validate());
    mesh.corners[0].position = 0;

    mesh.corners[0].texcoord = 1;
    try std.testing.expectError(error.InvalidTexcoord, mesh.validate());
    mesh.corners[0].texcoord = noIndex;
    try mesh.validate();

    mesh.corners[0].normal = 1;
    try std.testing.expectError(error.InvalidNormal, mesh.validate());
    mesh.corners[0].normal = noIndex;
    try mesh.validate();

    mesh.faceMaterials[0] = 1;
    try std.testing.expectError(error.InvalidMaterial, mesh.validate());
    mesh.faceMaterials[0] = noIndex;
    try mesh.validate();
}

test "validate treats noIndex as valid when attribute arrays are empty" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    mesh.positions = try mesh.allocator.dupe(Vec3, &.{.{ 0, 0, 0 }});
    mesh.faceVertexCounts = try mesh.allocator.dupe(u32, &.{1});
    mesh.faceMaterials = try mesh.allocator.dupe(u32, &.{noIndex});
    mesh.corners = try mesh.allocator.dupe(Index, &.{.{ .position = 0 }});

    try mesh.validate();

    mesh.corners[0].texcoord = 0;
    try std.testing.expectError(error.InvalidTexcoord, mesh.validate());
    mesh.corners[0].texcoord = noIndex;
    try mesh.validate();

    mesh.corners[0].normal = 0;
    try std.testing.expectError(error.InvalidNormal, mesh.validate());
    mesh.corners[0].normal = noIndex;
    try mesh.validate();

    mesh.faceMaterials[0] = 0;
    try std.testing.expectError(error.InvalidMaterial, mesh.validate());
    mesh.faceMaterials[0] = noIndex;
    try mesh.validate();
}

test "validateStructure checks color alignment" {
    var mesh = Mesh{ .allocator = std.testing.allocator };
    defer mesh.deinit();

    mesh.positions = try mesh.allocator.dupe(Vec3, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } });
    mesh.colors = try mesh.allocator.dupe(Vec3, &.{.{ 1, 1, 1 }});

    try std.testing.expectError(error.MisalignedColors, mesh.validateStructure());
}
