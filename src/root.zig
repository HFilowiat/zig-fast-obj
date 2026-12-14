// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Fifrok
//
// Sections derived from fast_obj Version 1.3
// MIT License
//
// Copyright (c) 2018-2021 Richard Knight
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

const std = @import("std");

const obj = @import("obj.zig");
const types = @import("types.zig");

pub const Vec2 = types.Vec2;
pub const Vec3 = types.Vec3;
pub const noIndex = types.noIndex;
pub const Texture = types.Texture;
pub const Material = types.Material;
pub const Index = types.Index;
pub const Group = types.Group;
pub const Mesh = types.Mesh;

pub const Error = obj.Error;
pub const ParseError = obj.ParseError;
pub const Parser = obj.Parser;

pub const MtlEntry = obj.MtlEntry;
pub const MissingMtl = obj.MissingMtl;
pub const MtlLoader = obj.MtlLoader;
pub const Attributes = obj.Attributes;
pub const Options = obj.Options;
pub const MtllibNames = obj.MtllibNames;
pub const MaterialLibrary = obj.MaterialLibrary;

pub const parse = obj.parse;
pub const parseTerminated = obj.parseTerminated;
pub const parseMtllibNames = obj.parseMtllibNames;
pub const parseMtl = obj.parseMtl;

/// Filesystem convenience layer (readFile, readFileIn).
pub const fs = @import("fs.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("types.zig");
    _ = @import("lex.zig");
    _ = @import("obj.zig");
    _ = @import("mtl.zig");
    _ = @import("fs.zig");
    _ = @import("fuzz.zig");
}
