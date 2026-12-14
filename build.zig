const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("obj", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mod_tests = b.addTest(.{
        .root_module = mod,
        // Fuzzing needs the LLVM backend. Self hosted backend can't build
        // the fuzz runner.
        .use_llvm = true,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.setCwd(b.path("."));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    const fuzz_step = b.step(
        "fuzz",
        "Fuzz the parser with arbitrary bytes (add --fuzz[=limit] for continuous fuzzing)",
    );
    fuzz_step.dependOn(&run_mod_tests.step);
}
