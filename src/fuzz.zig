// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok

//! Fuzz target for the OBJ and MTL parsers.
//!
//! Uses the fuzzer built into Zig.
//!
//!     zig build test          -> runs the corpus + an empty string as a
//!                                 smoke test (same path CI takes)
//!     zig build test --fuzz   -> continuously mutates inputs (add =limit
//!                                 to cap iterations)
//!
//! One iteration feeds arbitrary bytes to every entry point. `parse`
//! three times (as the OBJ body with the same bytes as the referenced
//! library, with attributes skipped, and through the lazy `MtlLoader`),
//! `parseMtl` standalone, and `parseMtllibNames` on the OBJ bytes.
//!
//! All three live in a single `std.testing.fuzz` target on purpose. The
//! build runner fuzzes only the first target of a test binary. Separate
//! targets would never see mutations under `zig build test --fuzz`.

const std = @import("std");

const Allocator = std.mem.Allocator;

const obj = @import("obj.zig");
const lex = @import("lex.zig");
const types = @import("types.zig");

/// Upper bound on a single fuzz input
const MAX_INPUT: usize = 64 * 1024;

/// An `mtllib` line. Every iteration exercises the material library
/// lookup instead of only the geometry path.
const PREFIX = "mtllib fuzz.mtl\n";

/// `MtlLoader` over fuzz bytes. `fuzz.mtl` exists with the input as its
/// contents. Every other name misses.
const FuzzLoader = struct {
    bytes: []const u8,

    fn load(ctx: *anyopaque, gpa: Allocator, joined: []const u8) Allocator.Error!?[]u8 {
        const self: *FuzzLoader = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, joined, "fuzz.mtl")) return null;
        const copy = try gpa.dupe(u8, self.bytes);
        return copy;
    }

    fn loader(self: *FuzzLoader) obj.MtlLoader {
        return .{ .ctx = self, .loadFn = load };
    }
};

test "fuzz the OBJ, MTL and mtllib-name scanners" {
    try std.testing.fuzz({}, fuzzAll, .{ .corpus = corpus });
}

fn fuzzAll(_: void, smith: *std.testing.Smith) !void {
    var storage: [PREFIX.len + MAX_INPUT]u8 = undefined;
    @memcpy(storage[0..PREFIX.len], PREFIX);

    const body_len = smith.slice(storage[PREFIX.len..]);
    const obj_bytes = storage[0 .. PREFIX.len + body_len];
    // The library entry hands the same bytes to the MTL parser. One input
    // covers both parsers.
    const mtl_bytes = storage[PREFIX.len .. PREFIX.len + body_len];

    const gpa = std.testing.allocator;

    // OBJ body with the bytes as the referenced library.
    const entries = [_]obj.MtlEntry{.{ .name = "fuzz.mtl", .bytes = mtl_bytes }};
    var mesh = try obj.parse(gpa, obj_bytes, .{ .mtls = &entries });
    defer mesh.deinit();

    // No matter the input, the per entry arrays must stay aligned and
    // the corner array must match the sum of the entry vertex counts.
    // Index ranges are deliberately NOT validated.
    try mesh.validateStructure();

    // The path that skips attributes must keep the same structure and
    // never leak a wrapped index.
    var stripped = try obj.parse(gpa, obj_bytes, .{ .attributes = .positions_only });
    defer stripped.deinit();
    try stripped.validateStructure();
    try std.testing.expectEqual(@as(usize, 0), stripped.texcoords.len);
    try std.testing.expectEqual(@as(usize, 0), stripped.normals.len);
    for (stripped.corners) |corner| {
        try std.testing.expect(corner.texcoord == types.noIndex);
        try std.testing.expect(corner.normal == types.noIndex);
    }

    // Lazy loader path. No preloaded entries. The scan resolves `mtllib`
    // names during the parse (`missingMtl` defaults to skipping names
    // that don't exist).
    var loader: FuzzLoader = .{ .bytes = mtl_bytes };
    var lazy = try obj.parse(gpa, obj_bytes, .{ .mtlLoader = loader.loader() });
    defer lazy.deinit();
    try lazy.validateStructure();

    var lib = try obj.parseMtl(gpa, mtl_bytes, "textures/");
    defer lib.deinit();

    // Every map field must be noIndex or point at a texture the library
    // holds.
    for (lib.materials) |material| {
        for ([_]u32{
            material.mapAmbient,    material.mapDiffuse,       material.mapSpecular,
            material.mapEmission,   material.mapTransmittance, material.mapShininess,
            material.mapRefraction, material.mapAlpha,         material.mapBump,
        }) |map| {
            try std.testing.expect(map == types.noIndex or map < lib.textures.len);
        }
    }
    for (lib.textures) |texture| {
        try std.testing.expect(texture.name.len != 0);
        try std.testing.expect(texture.path.len >= texture.name.len);
    }

    var names = try obj.parseMtllibNames(gpa, obj_bytes);
    defer names.deinit();

    // Reported names aren't empty, have no leading or trailing whitespace,
    // appear in the input, deduplicated and in order of first appearance.
    for (names.items, 0..) |name, i| {
        try std.testing.expect(name.len != 0);
        try std.testing.expect(!lex.isWhitespace(name[0]));
        try std.testing.expect(!lex.isWhitespace(name[name.len - 1]));
        try std.testing.expect(std.mem.indexOf(u8, obj_bytes, name) != null);
        for (names.items[0..i]) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, earlier, name));
        }
    }

    var again = try obj.parseMtllibNames(gpa, obj_bytes);
    defer again.deinit();
    try std.testing.expectEqual(names.items.len, again.items.len);
    for (names.items, again.items) |first, second| {
        try std.testing.expectEqualStrings(first, second);
    }
}

/// Seed corpus. Every directive and index form, plus edge cases. A normal
/// `zig build test` keeps exercising them even when no fuzzer runs.
/// Parses every input with a library named `fuzz.mtl` available (covers
/// MTL parsing).
const obj_corpus = [_][]const u8{
    "\n",
    "# comment\n",
    "\x00\xff\xfe\n", // binary garbage

    // Vertex data
    "v 1 2 3\n",
    "v\t1\t2\t3\n", // tab separators
    "v 1 2 3 0.5 0.25 0.75\n", // vertex colors
    "v 1e20 1e-99 1e\n", // exponent clamping
    "v\n", // missing floats, v==0 aborts the line
    "vt 0.5 0.5\n",
    "vt\n", // bare prefix fires, missing floats
    "vn 0 1 0\n",
    "vn\n",

    // Face index forms
    "f 1 2 3\n",
    "f 1/2 3/4 5/6\n",
    "f 1//1 2//2 3//3\n",
    "f 1/2/3 4/5/6 7/8/9\n",
    "f -1 -2 -3\n", // negative (relative) corners
    "f 0 0 0\n", // v==0 aborts the line
    "f -999999 1 2\n", // over negative index wraps
    "f 1 2 3", // if no trailing newline parse needs to append it
    "f\n", // face with no vertices

    // Line elements (lineFlags)
    "l 1 2\n",
    "l 1/2 2/3\n",
    "l\n",

    // Objects, groups, materials
    "o name\n",
    "o\n",
    "g group1 group2\n",
    "usemtl mat\n", // missing material -> fallback
    "usemtl \n",
    "mtllib missing.mtl\n", // unresolved
    "mtllib\n",
    "mtllib sub/dir/lib.mtl\n",
    "mtllib fuzz.mtl\n", // resolves to the fuzz provided library

    // Prefix lookaheads and unknown directives
    "m\n",
    "u\n",
    "mtli\n",
    "usem\n",
    "s off\n", // unknown directive is skipped
    "v 1 2 3\r\n", // CRLF line ending

    // A small kitchen sink file
    "# kiln\n" ++
        "mtllib fuzz.mtl\n" ++
        "o bowl\n" ++
        "g rim\n" ++
        "v 0 0 0\n" ++
        "v 1 0 0\n" ++
        "v 1 1 0\n" ++
        "vt 0 0\n" ++
        "vn 0 0 1\n" ++
        "usemtl clay\n" ++
        "f 1/1/1 2/1/1 3/1/1\n" ++
        "l 1 2\n",

    // The same file without the library, skip policy
    "# kiln\n" ++
        "mtllib nope.mtl\n" ++
        "o bowl\n" ++
        "g rim\n" ++
        "v 0 0 0\n" ++
        "v 1 0 0\n" ++
        "v 1 1 0\n" ++
        "usemtl clay\n" ++
        "f 1 1 1 2 2 2\n",
};

/// Seed corpus for the standalone MTL parser. Covers every directive it
/// reads, the `map_*` prefix chains, truncations at each prefix length,
/// plus binary garbage.
const mtl_corpus = [_][]const u8{
    "\n",
    "# comment\n",
    "\x00\xff\xfe\n",

    // Material declarations
    "newmtl only_name\n",
    "newmtl \n",
    "newmt\n",
    "newmtl long name with spaces\n",

    // Scalars and triples
    "Kd 0.5 0.5 0.5\n",
    "Ka 1 1 1\nKs 0.2 0.2 0.2\nKe 0 0 0\nKt 0 0 0\n",
    "Ns 32.0\nNi 1.45\nd 0.5\nillum 2\n",
    "Kd\n",
    "Ns\n",
    "d\n",
    "illum\n",

    // Texture maps, including every prefix length that fires
    "map_Ka a.png\nmap_Kd b.png\nmap_Ks c.png\n",
    "map_Ke e.png\nmap_Kt t.png\nmap_Ns s.png\nmap_Ni r.png\n",
    "map_d d.png\n",
    "map_bump bump.png\nbump b2.png\ndisp dp.png\ndecal dc.png\nrefl rf.png\n",
    "map_Kd\ttab.png\n",
    "map_Kd\n", // no name
    "map_Kd -s 1 1 1 a.png\n", // options are rejected
    "ma\nmap\nmap_K\nmap_Kd\n",

    // Unknown directives
    "s off\nTr 0\n",

    // CRLF and a missing trailing newline
    "newmtl win\r\nKd 1 0 0\r\n",
    "newmtl tail\nKd 0 1 0",

    // Kitchen sink with a texture reference
    "newmtl clay\nKd 0.7 0.3 0.2\nNs 10\nmap_Kd textures/clay.png\n",
};

/// Seed corpus for the `mtllib` scan. Covers placement, separators,
/// deduplication and truncations.
const names_corpus = [_][]const u8{
    "\n",
    "mtllib\n",
    "mtllib \n",
    "mtllib a.mtl\n",
    "mtllib a.mtl\nmtllib a.mtl\n", // dedup
    "mtllib a.mtl\nmtllib b.mtl\n",
    "mtllib sub/dir/lib.mtl\n",
    "mtllib sub\\dir\\lib.mtl\n",
    "  mtllib  spaced name.mtl  \n",
    "\tmtllib\ttab.mtl\r\n",
    "mtllibx\n",
    "mtli\n",
    "usemtl a.mtl\n",
    "# mtllib commented.mtl\n",
    "mtllib sub dir/lib.mtl extra.mtl\n",
    "mtllib tail.mtl", // no trailing newline
    "\x00mtllib\xff.mtl\n",
};

const corpus: []const []const u8 = &(obj_corpus ++ mtl_corpus ++ names_corpus);
