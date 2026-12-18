// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
// MTL parsing derived from fast_obj Version 1.3, MIT License,
// Copyright (c) 2018-2021 Richard Knight (full text in root.zig).
//! MTL parsing

const std = @import("std");

const lex = @import("lex.zig");
const obj = @import("obj.zig");
const types = @import("types.zig");

const isWhitespace = lex.isWhitespace;
const parseInt = lex.parseInt;
// Out of line so each MTL opcode doesn't inline the float fast path.
inline fn parseFloat(ptr: [*]const u8, val: *f32) [*]const u8 {
    return @call(.never_inline, lex.parseFloatMtl, .{ ptr, val });
}
const skipLine = lex.skipLine;
const skipName = lex.skipName;
const skipWhitespace = lex.skipWhitespace;
const stringConcat = lex.stringConcat;
const stringCopy = lex.stringCopy;
const stringEqual = lex.stringEqual;
const stringFixSeparators = lex.stringFixSeparators;

const Material = types.Material;

pub const Error = std.mem.Allocator.Error;

/// fast_obj's read_mtl_triple helper around the number lexer.
fn readMtlTriple(ptr: [*]const u8, val: *types.Vec3) [*]const u8 {
    var p = parseFloat(ptr, &val[0]);
    p = parseFloat(p, &val[1]);
    p = parseFloat(p, &val[2]);
    return p;
}

/// `map_* <name>` (fast_obj's read_map) dedups by name, with indices into
/// `Mesh.textures` starting at 0. Rejects texture options after a '-'
/// because fast_obj doesn't support them, and ignores an empty name. The
/// path joins the base path from parse time with the name and gets its
/// separators fixed, like C.
fn readMap(parser: *obj.Parser, ptr: [*]const u8, idx: *u32) Error![*]const u8 {
    const gpa = parser.gpa;

    var p = skipWhitespace(ptr);

    if (p[0] == '-') return p;

    const s = p;
    p = skipName(p);
    const e = p;

    // Empty map name (for example, a bare `map_Kd` line) means "no texture".
    if (s == e) return p;

    // Out of line so the MTL opcode handler doesn't carry lookup setup.
    const found = try @call(.never_inline, obj.Parser.findTextureIndex, .{ parser, s, e });
    const i: usize = if (found) |value| @as(usize, value) else parser.textures.items.len;

    if (i == parser.textures.items.len) {
        const name = try stringCopy(gpa, s, e);
        errdefer gpa.free(name);

        const path = try stringConcat(gpa, parser.base, s, e);
        errdefer gpa.free(path);

        stringFixSeparators(path);
        try parser.textures.append(gpa, .{ .name = name, .path = path });
    }

    idx.* = @intCast(i);

    return p;
}

/// Parses a whole .mtl file's contents into the parser's materials and
/// textures (fast_obj's read_mtllib without the file I/O, which C does
/// through callbacks). Here the bytes arrive as a slice.
///
/// Like C, treats the input as ending in a newline. If it doesn't, parses
/// a padded copy instead (C allocates n+1 and appends '\n' itself).
pub fn readMtlLib(parser: *obj.Parser, contents: []const u8) Error!void {
    const gpa = parser.gpa;

    var src = try lex.terminated(gpa, contents);
    defer src.deinit(gpa);

    const buf = src.buf;

    var mtl: Material = .{};
    var found_d = false;
    var seen_named = false;
    var orphaned_has_params = false;

    errdefer if (mtl.name.len != 0) gpa.free(mtl.name);

    const start = buf.ptr;
    const end = start + buf.len;
    var p = start;

    while (p != end) {
        p = skipWhitespace(p);

        switch (p[0]) {
            'n' => {
                p += 1;
                if (p[0] == 'e' and p[1] == 'w' and p[2] == 'm' and p[3] == 't' and p[4] == 'l' and isWhitespace(p[5])) {
                    // Flush pending material when it has a name, or when
                    // parameters appeared before the first `newmtl`.
                    if (mtl.name.len != 0 or orphaned_has_params) {
                        try parser.materials.append(gpa, mtl);
                        mtl = .{};
                        found_d = false;
                    }

                    p += 5;

                    while (isWhitespace(p[0])) p += 1;

                    const s = p;
                    p = skipName(p);

                    mtl.name = try stringCopy(gpa, s, p);
                    seen_named = true;
                    orphaned_has_params = false;
                }
            },

            'K' => {
                if (!seen_named) orphaned_has_params = true;
                if (p[1] == 'a') {
                    p = readMtlTriple(p + 2, &mtl.ambient);
                } else if (p[1] == 'd') {
                    p = readMtlTriple(p + 2, &mtl.diffuse);
                } else if (p[1] == 's') {
                    p = readMtlTriple(p + 2, &mtl.specular);
                } else if (p[1] == 'e') {
                    p = readMtlTriple(p + 2, &mtl.emission);
                } else if (p[1] == 't') {
                    p = readMtlTriple(p + 2, &mtl.transmittance);
                }
            },

            'N' => {
                if (!seen_named) orphaned_has_params = true;
                if (p[1] == 's') {
                    p = parseFloat(p + 2, &mtl.shininess);
                } else if (p[1] == 'i') {
                    p = parseFloat(p + 2, &mtl.refraction);
                }
            },

            'T' => {
                if (!seen_named) orphaned_has_params = true;
                if (p[1] == 'r') {
                    var tr: f32 = undefined;
                    p = parseFloat(p + 2, &tr);
                    if (!found_d) {
                        mtl.alpha = 1.0 - tr;
                    }
                } else if (p[1] == 'f') {
                    p = readMtlTriple(p + 2, &mtl.transmissionFilter);
                }
            },

            'd' => {
                if (isWhitespace(p[1])) {
                    if (!seen_named) orphaned_has_params = true;
                    p = parseFloat(p + 1, &mtl.alpha);
                    found_d = true;
                }
            },

            'i' => {
                p += 1;
                if (p[0] == 'l' and p[1] == 'l' and p[2] == 'u' and p[3] == 'm' and isWhitespace(p[4])) {
                    if (!seen_named) orphaned_has_params = true;
                    var value: i32 = undefined;
                    p = skipWhitespace(p + 4);
                    p = parseInt(p, &value);
                    mtl.illumination = @bitCast(value);
                }
            },

            'b' => {
                if ((p[1] == 'u' and p[2] == 'm' and p[3] == 'p') and isWhitespace(p[4])) {
                    if (!seen_named) orphaned_has_params = true;
                    p = try readMap(parser, p + 4, &mtl.mapBump);
                }
            },

            'm' => {
                p += 1;
                if (p[0] == 'a' and p[1] == 'p' and p[2] == '_') {
                    p += 3;
                    if (!seen_named) orphaned_has_params = true;
                    if (p[0] == 'K') {
                        p += 1;
                        if (p[0] != '\n' and isWhitespace(p[1])) {
                            if (p[0] == 'a') {
                                p = try readMap(parser, p + 1, &mtl.mapAmbient);
                            } else if (p[0] == 'd') {
                                p = try readMap(parser, p + 1, &mtl.mapDiffuse);
                            } else if (p[0] == 's') {
                                p = try readMap(parser, p + 1, &mtl.mapSpecular);
                            } else if (p[0] == 'e') {
                                p = try readMap(parser, p + 1, &mtl.mapEmission);
                            } else if (p[0] == 't') {
                                p = try readMap(parser, p + 1, &mtl.mapTransmittance);
                            }
                        }
                    } else if (p[0] == 'N') {
                        p += 1;
                        if (p[0] != '\n' and isWhitespace(p[1])) {
                            if (p[0] == 's') {
                                p = try readMap(parser, p + 1, &mtl.mapShininess);
                            } else if (p[0] == 'i') {
                                p = try readMap(parser, p + 1, &mtl.mapRefraction);
                            }
                        }
                    } else if (p[0] == 'd') {
                        p += 1;
                        if (isWhitespace(p[0])) {
                            p = try readMap(parser, p, &mtl.mapAlpha);
                        }
                    } else if ((p[0] == 'b' or p[0] == 'B') and
                        p[1] == 'u' and p[2] == 'm' and p[3] == 'p' and isWhitespace(p[4]))
                    {
                        p = try readMap(parser, p + 4, &mtl.mapBump);
                    }
                }
            },

            '#' => {},
            else => {},
        }

        p = skipLine(p);
    }

    if (mtl.name.len != 0 or orphaned_has_params) {
        try parser.materials.append(gpa, mtl);
    }
}

// Tests

const testing = std.testing;
const eql = std.meta.eql;

test "readMtlLib flushes materials on newmtl and parses all parameters" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    // No trailing newline on purpose. Exercises the path that pads a copy
    const src =
        \\# exported by hand
        \\newmtl matte
        \\Kd 0.5 0.25 0.75
        \\Ka 0.25 0.5 0.75
        \\Ks 0.75 0.5 0.25
        \\Ke 0.125 0.25 0.5
        \\Kt 0.5 0.125 0.25
        \\Tf 0.25 0.75 0.5
        \\Ns 10
        \\Ni 1.5
        \\
        \\newmtl shiny
        \\Kd 1 1 1
        \\Ns 100
        \\Tr 0.5
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);

    const matte = parser.materials.items[0];
    try testing.expectEqualStrings("matte", matte.name);
    try testing.expect(eql([_]f32{ 0.5, 0.25, 0.75 }, matte.diffuse));
    try testing.expect(eql([_]f32{ 0.25, 0.5, 0.75 }, matte.ambient));
    try testing.expect(eql([_]f32{ 0.75, 0.5, 0.25 }, matte.specular));
    try testing.expect(eql([_]f32{ 0.125, 0.25, 0.5 }, matte.emission));
    try testing.expect(eql([_]f32{ 0.5, 0.125, 0.25 }, matte.transmittance));
    try testing.expect(eql([_]f32{ 0.25, 0.75, 0.5 }, matte.transmissionFilter));
    try testing.expectEqual(@as(f32, 10.0), matte.shininess);
    try testing.expectEqual(@as(f32, 1.5), matte.refraction);
    try testing.expect(!matte.fallback); // mtllib materials aren't fallbacks

    const shiny = parser.materials.items[1];
    try testing.expectEqualStrings("shiny", shiny.name);
    try testing.expectEqual(@as(f32, 100.0), shiny.shininess);
    // Tr with no d before it → d = 1 - Tr
    try testing.expectEqual(@as(f32, 0.5), shiny.alpha);
}

test "readMtlLib handles Tr and d precedence inside a material" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl tr_first
        \\Tr 0.25
        \\newmtl d_second
        \\d 0.5
        \\Tr 0.9
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);
    // Tr alone converts to d
    try testing.expectEqual(@as(f32, 0.75), parser.materials.items[0].alpha);
    // a later Tr doesn't override an earlier d line
    try testing.expectEqual(@as(f32, 0.5), parser.materials.items[1].alpha);
}

test "readMtlLib resets found_d for each new material" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl a
        \\d 0.5
        \\newmtl b
        \\Tr 0.25
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);
    try testing.expectEqual(@as(f32, 0.5), parser.materials.items[0].alpha);
    try testing.expectEqual(@as(f32, 0.75), parser.materials.items[1].alpha);
}

test "readMtlLib reads illum values correctly" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl unlit
        \\newmtl lit
        \\illum 3
        \\newmtl flat
        \\illum 2
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 3), parser.materials.items.len);
    try testing.expectEqual(@as(u32, 1), parser.materials.items[0].illumination); // default
    try testing.expectEqual(@as(u32, 3), parser.materials.items[1].illumination);
    try testing.expectEqual(@as(u32, 2), parser.materials.items[2].illumination);
}

test "readMtlLib does not merge directives written before the first newmtl" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\Kd 1 0 0
        \\newmtl merged
        \\Ns 7
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 2), parser.materials.items.len);
    try testing.expectEqual(@as(usize, 0), parser.materials.items[0].name.len);
    try testing.expect(eql([_]f32{ 1, 0, 0 }, parser.materials.items[0].diffuse));
    try testing.expectEqualStrings("merged", parser.materials.items[1].name);
    try testing.expectEqual(@as(f32, 7.0), parser.materials.items[1].shininess);
    try testing.expect(eql([_]f32{ 1, 1, 1 }, parser.materials.items[1].diffuse));

    var parser2 = obj.Parser.init(gpa, .{});
    defer parser2.deinit();
    try readMtlLib(&parser2, "Kd 0 1 0\n");
    try testing.expectEqual(@as(usize, 1), parser2.materials.items.len);
    try testing.expectEqual(@as(usize, 0), parser2.materials.items[0].name.len);
    try testing.expect(eql([_]f32{ 0, 1, 0 }, parser2.materials.items[0].diffuse));
}

test "readMap dedups textures with 0-based indices and rejects options" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl t
        \\map_Kd tex/wood.png
        \\map_Ks tex/wood.png
        \\map_Ka -s 1 1 1 tex/other.png
        \\map_Bump normal.png
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 1), parser.materials.items.len);
    const m = parser.materials.items[0];

    try testing.expectEqual(@as(usize, 2), parser.textures.items.len);
    try testing.expectEqualStrings("tex/wood.png", parser.textures.items[0].name);

    // same file referenced from two slots → one texture, same index
    try testing.expectEqual(@as(u32, 0), m.mapDiffuse);
    try testing.expectEqual(@as(u32, 0), m.mapSpecular);

    // Doesn't support options after '-'. Index stays at default and the
    // parser never reads the texture
    try testing.expectEqual(types.noIndex, m.mapAmbient);

    try testing.expectEqual(@as(u32, 1), m.mapBump);

    // no base path set → path is only the name, with native separators
    const expected_path = try std.fmt.allocPrint(gpa, "tex{c}wood.png", .{lex.separator});
    defer gpa.free(expected_path);
    try testing.expectEqualStrings(expected_path, parser.textures.items[0].path);
    try testing.expectEqualStrings("normal.png", parser.textures.items[1].name);
}

test "readMap joins the base path and fixes separators in the path only" {
    const gpa = testing.allocator;
    const base = try gpa.dupe(u8, "models/");
    defer gpa.free(base);
    var parser = obj.Parser.init(gpa, .{ .base = base });
    defer parser.deinit();

    const src =
        \\newmtl t
        \\map_Kd tex\brick.png
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 1), parser.textures.items.len);
    // the name keeps the original bytes...
    try testing.expectEqualStrings("tex\\brick.png", parser.textures.items[0].name);
    // ...the path gets the base prepended and separators fixed
    const expected_path = try std.fmt.allocPrint(
        gpa,
        "models{c}tex{c}brick.png",
        .{ lex.separator, lex.separator },
    );
    defer gpa.free(expected_path);
    try testing.expectEqualStrings(expected_path, parser.textures.items[0].path);
}

test "readMtlLib fills all nine texture map slots" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl all
        \\map_Ka a.png
        \\map_Kd d.png
        \\map_Ks s.png
        \\map_Ke e.png
        \\map_Kt t.png
        \\map_Ns ns.png
        \\map_Ni ni.png
        \\map_d dd.png
        \\map_bump b.png
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 9), parser.textures.items.len);
    const m = parser.materials.items[0];
    try testing.expectEqual(@as(u32, 0), m.mapAmbient);
    try testing.expectEqual(@as(u32, 1), m.mapDiffuse);
    try testing.expectEqual(@as(u32, 2), m.mapSpecular);
    try testing.expectEqual(@as(u32, 3), m.mapEmission);
    try testing.expectEqual(@as(u32, 4), m.mapTransmittance);
    try testing.expectEqual(@as(u32, 5), m.mapShininess);
    try testing.expectEqual(@as(u32, 6), m.mapRefraction);
    try testing.expectEqual(@as(u32, 7), m.mapAlpha);
    try testing.expectEqual(@as(u32, 8), m.mapBump);
}

test "readMtlLib accepts a bare bump line" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl t
        \\bump bare.png
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 1), parser.textures.items.len);
    try testing.expectEqualStrings("bare.png", parser.textures.items[0].name);
    try testing.expectEqual(@as(u32, 0), parser.materials.items[0].mapBump);
}

test "readMtlLib ignores bare map directives without a name" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    const src =
        \\newmtl t
        \\map_K
        \\map_N
        \\map_Kd
        \\map_Ns
        \\map_d
    ;
    try readMtlLib(&parser, src);

    try testing.expectEqual(@as(usize, 0), parser.textures.items.len);
    const m = parser.materials.items[0];
    try testing.expectEqual(types.noIndex, m.mapDiffuse);
    try testing.expectEqual(types.noIndex, m.mapShininess);
    try testing.expectEqual(types.noIndex, m.mapAlpha);
}

test "readMtlLib accepts empty, comment-only and newline-terminated input" {
    const gpa = testing.allocator;
    var parser = obj.Parser.init(gpa, .{});
    defer parser.deinit();

    try readMtlLib(&parser, "");
    try readMtlLib(&parser, "# just a comment\n   \n\t\r\n");
    try testing.expectEqual(@as(usize, 0), parser.materials.items.len);
    try testing.expectEqual(@as(usize, 0), parser.textures.items.len);

    // ends with '\n' → parses in place, no copy
    try readMtlLib(&parser, "newmtl end\nKd 1 1 1\n");
    try testing.expectEqual(@as(usize, 1), parser.materials.items.len);
    try testing.expectEqualStrings("end", parser.materials.items[0].name);
}
