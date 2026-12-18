// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
//! Filesystem wrapper.
//! This module is a convenience layer for callers that want to
//! load an OBJ and the material libraries it references from disk, like
//! fast_obj's fast_obj_read.

const std = @import("std");

const obj = @import("obj.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Mesh = types.Mesh;

/// Parse failures and one filesystem specific failure (`readFile`
/// reports an OBJ it can't open as `CannotOpenFile`).
pub const Error = obj.Error || error{CannotOpenFile};

/// Below this size the read loop beats mmap.
const mmap_threshold: usize = 1024 * 1024;

/// Base path for relative material/texture references
pub fn extractBase(path: []const u8) ?[]const u8 {
    const sep = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return null;
    return path[0 .. sep + 1];
}

/// Reads an OBJ from the current working directory, see `readFileIn`.
pub fn readFile(
    io: std.Io,
    gpa: Allocator,
    path: []const u8,
    options: obj.Options,
) Error!Mesh {
    return readFileIn(std.Io.Dir.cwd(), io, gpa, path, options);
}

/// Reads an OBJ file and the `mtllib`s it references in a single scan.
/// Loads each library on first use during the parse, like fast_obj's own
/// file layer (there's no separate `mtllib` scan before the parse).
///
/// Derives the base path for `mtllib`/texture references from `path`
/// unless `options.base` is set. `options.mtls` entries supplied by the
/// caller take priority. Handles unreadable libraries according to
/// `options.missingMtl`.
pub fn readFileIn(
    dir: std.Io.Dir,
    io: std.Io,
    gpa: Allocator,
    path: []const u8,
    options: obj.Options,
) Error!Mesh {
    var opts = options;

    if (opts.base.len == 0) {
        if (extractBase(path)) |base| opts.base = base;
    }

    // Leaves a caller supplied loader alone.
    if (opts.mtlLoader == null) {
        var loader_ctx: LoaderCtx = .{ .dir = dir, .io = io };
        opts.mtlLoader = .{ .ctx = &loader_ctx, .loadFn = LoaderCtx.load };
    }

    const file = dir.openFile(io, path, .{ .allow_directory = false }) catch
        return error.CannotOpenFile;
    defer file.close(io);

    const stat = file.stat(io) catch return error.CannotOpenFile;
    if (stat.kind != .file) return error.CannotOpenFile;
    const size = std.math.cast(usize, stat.size) orelse return error.CannotOpenFile;

    var parser = obj.Parser.init(gpa, opts);
    defer parser.deinit();

    if (size != 0) {
        if (size > mmap_threshold) {
            const mapped: ?std.Io.File.MemoryMap = file.createMemoryMap(io, .{
                .len = size,
                .protection = .{ .read = true, .write = false },
            }) catch null;

            if (mapped) |mm_const| {
                var mm = mm_const;
                defer mm.destroy(io);
                try parser.parseSlice(mm.memory);
                return parser.finalize();
            }
        }

        try streamFile(&parser, file, io);
    }

    return parser.finalize();
}

/// Falls back to chunked reads when the `Io` implementation can't map
/// the file.
fn streamFile(parser: *obj.Parser, file: std.Io.File, io: std.Io) Error!void {
    var buf: [64 * 1024]u8 = undefined;

    while (true) {
        const n = file.readStreaming(io, &.{buf[0..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.CannotOpenFile,
        };
        if (n == 0) break;
        try parser.parseSlice(buf[0..n]);
    }
}

/// `obj.MtlLoader` implementation rooted at a directory.
const LoaderCtx = struct {
    dir: std.Io.Dir,
    io: std.Io,

    fn load(ctx: *anyopaque, gpa: Allocator, joined: []const u8) Allocator.Error!?[]u8 {
        const self: *LoaderCtx = @ptrCast(@alignCast(ctx));
        return readFileTerminated(self.dir, self.io, gpa, joined) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // An unreadable library counts as missing, like fast_obj
            // does. `options.missingMtl` decides what happens next.
            else => return null,
        };
    }
};

/// Reads a whole file into one allocation of size + 1 and appends '\n'.
/// `Dir.readFileAlloc` grows a list geometrically and shrinks it
/// afterwards, which copies the file several times. Material libraries
/// still come in as one slice.
fn readFileTerminated(dir: std.Io.Dir, io: std.Io, gpa: Allocator, path: []const u8) Error![]u8 {
    const file = dir.openFile(io, path, .{ .allow_directory = false }) catch
        return error.CannotOpenFile;
    defer file.close(io);

    const stat = file.stat(io) catch return error.CannotOpenFile;
    if (stat.kind != .file) return error.CannotOpenFile;

    const size = std.math.cast(usize, stat.size) orelse return error.CannotOpenFile;
    const bytes = gpa.alloc(u8, size + 1) catch return error.OutOfMemory;
    errdefer gpa.free(bytes);

    if (size != 0) {
        var buffers = [_][]u8{bytes[0..size]};
        var file_reader = file.reader(io, &.{});
        file_reader.interface.readVecAll(&buffers) catch return error.CannotOpenFile;
    }
    bytes[size] = '\n';

    return bytes;
}

// Tests

const testing = std.testing;

/// Builds a cwd relative path to a file in the testing tmpDir under
/// `.zig-cache/tmp/<sub_path>/`.
fn tmpFilePath(gpa: Allocator, tmp: *const testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

test "extractBase keeps everything through the last separator" {
    // the result borrows the input
    try testing.expectEqualStrings("models/meshes/", extractBase("models/meshes/cube.obj").?);

    // other separator flavor wins when it occurs later
    try testing.expectEqualStrings("models\\sub/", extractBase("models\\sub/cube.obj").?);

    try testing.expectEqual(@as(?[]const u8, null), extractBase("cube.obj"));
}

test "readFile parses a small OBJ and its mtllib" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var mesh = try readFile(io, testing.allocator, "src/testdata/cube.obj", .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 8), mesh.positions.len);
    try testing.expectEqual(@as(usize, 4), mesh.texcoords.len);
    try testing.expectEqual(@as(usize, 6), mesh.normals.len);
    try testing.expectEqual(@as(usize, 0), mesh.colors.len);

    try testing.expectEqual(@as(usize, 6), mesh.faceVertexCounts.len);
    try testing.expectEqualSlices(u32, &.{ 4, 4, 4, 4, 4, 4 }, mesh.faceVertexCounts);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, 1, 1 }, mesh.faceMaterials);
    try testing.expectEqual(@as(usize, 0), mesh.lineFlags.len); // no 'l' lines
    try testing.expectEqual(@as(usize, 24), mesh.corners.len);

    // both materials came from the mtllib
    try testing.expectEqual(@as(usize, 2), mesh.materials.len);
    const shell = mesh.materials[0];
    try testing.expectEqualStrings("shell", shell.name);
    try testing.expect(!shell.fallback);
    try testing.expectEqual(@as(f32, 32.0), shell.shininess);
    try testing.expectEqual(@as(u32, 2), shell.illumination);
    try testing.expectEqual(@as(u32, 0), shell.mapDiffuse);

    const trim = mesh.materials[1];
    try testing.expectEqualStrings("trim", trim.name);
    try testing.expectEqual(@as(u32, 1), trim.mapSpecular);
    try testing.expectEqual(@as(u32, 2), trim.mapBump);

    // three texture maps, paths joined onto the OBJ's base
    try testing.expectEqual(@as(usize, 3), mesh.textures.len);
    try testing.expectEqualStrings("textures/cube.png", mesh.textures[0].name);
    const expected_path = try std.fs.path.join(gpa, &.{ "src", "testdata", "textures", "cube.png" });
    defer gpa.free(expected_path);
    try testing.expectEqualStrings(expected_path, mesh.textures[0].path);

    // one 'o' line with all six faces, three 'g' pairs (first name wins)
    try testing.expectEqual(@as(usize, 1), mesh.objects.len);
    try testing.expectEqualStrings("cube", mesh.objects[0].name);
    try testing.expectEqual(@as(usize, 6), mesh.objects[0].entryCount);

    try testing.expectEqual(@as(usize, 3), mesh.groups.len);
    try testing.expectEqualStrings("front", mesh.groups[0].name);
    try testing.expectEqual(@as(usize, 2), mesh.groups[0].entryCount);
    try testing.expectEqual(@as(usize, 2), mesh.groups[1].entryCount);
    try testing.expectEqual(@as(usize, 2), mesh.groups[2].entryCount);
    try testing.expectEqual(@as(usize, 4), mesh.groups[2].entryOffset);
}

test "readFile skips a missing mtllib without failing (fast_obj behavior)" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "orphan.obj",
        .data = "mtllib does_not_exist.mtl\nv 1 2 3\nf 1 1 1\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "orphan.obj");
    defer gpa.free(path);

    var mesh = try readFile(io, gpa, path, .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.positions.len);
    try testing.expectEqual(@as(usize, 1), mesh.faceVertexCounts.len);
    try testing.expectEqual(@as(usize, 0), mesh.materials.len);
}

test "readFile follows fail policy for missing mtllib" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "orphan.obj",
        .data = "mtllib does_not_exist.mtl\nv 1 2 3\nf 1 1 1\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "orphan.obj");
    defer gpa.free(path);

    try testing.expectError(
        error.MissingMtl,
        readFile(io, gpa, path, .{ .missingMtl = .fail }),
    );
}

test "readFile singleMtl mode ignores referenced name" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "single.obj",
        .data = "mtllib not_on_disk.mtl\nv 1 2 3\nusemtl from_memory\nf 1 1 1\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "single.obj");
    defer gpa.free(path);

    var mesh = try readFile(io, gpa, path, .{ .singleMtl = "newmtl from_memory\nKd 0.5 0.5 0.5\n" });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("from_memory", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "readFile parses an mtllib if the name contains spaces" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "spaced.obj",
        .data = "mtllib my cube.mtl\nv 1 2 3\nusemtl spaced\nf 1 1 1\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "my cube.mtl",
        .data = "newmtl spaced\nKd 0.2 0.4 0.6\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "spaced.obj");
    defer gpa.free(path);

    var mesh = try readFile(io, gpa, path, .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("spaced", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "readFile loads a backslash mtllib reference from disk" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "textures");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "win.obj",
        .data = "mtllib textures\\cube.mtl\nv 1 2 3\nusemtl win_mat\nf 1 1 1\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "textures/cube.mtl",
        .data = "newmtl win_mat\nKd 0.3 0.6 0.9\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "win.obj");
    defer gpa.free(path);

    var mesh = try readFile(io, gpa, path, .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("win_mat", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "readFile explicit base override" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_dir = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, "data" });
    defer gpa.free(data_dir);
    try tmp.dir.createDirPath(io, "data");

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "data/lib.mtl",
        .data = "newmtl base_material\nKd 0.1 0.2 0.3\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "base.obj",
        .data = "mtllib lib.mtl\nv 1 2 3\nusemtl base_material\nf 1 1 1\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "base.obj");
    defer gpa.free(path);

    const base = try std.fmt.allocPrint(gpa, "{s}/", .{data_dir});
    defer gpa.free(base);

    var mesh = try readFile(io, gpa, path, .{ .base = base });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("base_material", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "readFile parses an empty OBJ file" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Exercises the read path for an empty file.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "empty.obj", .data = "" });
    const path = try tmpFilePath(gpa, &tmp, "empty.obj");
    defer gpa.free(path);

    var mesh = try readFile(io, gpa, path, .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 0), mesh.positions.len);
    try testing.expectEqual(@as(usize, 0), mesh.faceVertexCounts.len);
    try testing.expectEqual(@as(usize, 0), mesh.materials.len);
}

test "readFile errors CannotOpenFile, missing OBJ" {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    try testing.expectError(
        error.CannotOpenFile,
        readFile(io, testing.allocator, "src/testdata/not_here.obj", .{}),
    );
}

test "readFile prefers caller supplied bytes over read" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "embedded.obj",
        .data = "mtllib virtual.mtl\nv 1 2 3\nf 1 1 1\n",
    });
    const path = try tmpFilePath(gpa, &tmp, "embedded.obj");
    defer gpa.free(path);

    const virtual_mtl = "newmtl from_memory\nKd 0.1 0.2 0.3\n";
    var mesh = try readFile(io, gpa, path, .{
        .mtls = &.{.{ .name = "virtual.mtl", .bytes = virtual_mtl }},
    });
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.materials.len);
    try testing.expectEqualStrings("from_memory", mesh.materials[0].name);
    try testing.expect(!mesh.materials[0].fallback);
}

test "readFileIn reads relative to the directory" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "inside.obj",
        .data = "v 1 2 3\nf 1 1 1\n",
    });

    var mesh = try readFileIn(tmp.dir, io, gpa, "inside.obj", .{});
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 1), mesh.positions.len);
    try testing.expectEqual(@as(usize, 1), mesh.faceVertexCounts.len);
}
