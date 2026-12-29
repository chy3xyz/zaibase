const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── Library module ──────────────────────────────────────────────
    const lib_mod = b.addModule("zaibase", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // ── Executable ──────────────────────────────────────────────────
    const exe = b.addExecutable(.{
        .name = "zaibase",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("zaibase", lib_mod);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the zaibase executable");
    run_step.dependOn(&run_cmd.step);

    // ── Tests ───────────────────────────────────────────────────────
    const root_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    root_tests.root_module.addImport("zaibase", lib_mod);
    const run_root_tests = b.addRunArtifact(root_tests);

    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    integration_tests.root_module.addImport("zaibase", lib_mod);
    const run_integration_tests = b.addRunArtifact(integration_tests);

    const test_step = b.step("test", "Run zaibase unit and integration tests");
    test_step.dependOn(&run_root_tests.step);
    test_step.dependOn(&run_integration_tests.step);

    // ── Example executables ────────────────────────────────────────
    // Every example is compiled by "zig build" so a stale example cannot
    // silently rot against API changes.
    const examples = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "logging-basic", .path = "examples/logging_basic_demo.zig" },
        .{ .name = "logging-multi-sink", .path = "examples/logging_multi_sink_demo.zig" },
        .{ .name = "logging-method-trace", .path = "examples/logging_method_trace_demo.zig" },
        .{ .name = "logging-summary-trace", .path = "examples/logging_summary_trace_demo.zig" },
        .{ .name = "logging-redaction", .path = "examples/logging_redaction_demo.zig" },
        .{ .name = "business-services", .path = "examples/business_services_demo.zig" },
        .{ .name = "repo-health-check", .path = "examples/repo_health_check_demo.zig" },
        .{ .name = "script-markdown-fetch", .path = "examples/script_markdown_fetch_demo.zig" },
        .{ .name = "tooling-observability", .path = "examples/tooling_observability_demo.zig" },
        .{ .name = "workflow-observability", .path = "examples/workflow_observability_demo.zig" },
        .{ .name = "mcp-tools", .path = "examples/mcp_tools_demo.zig" },
        .{ .name = "swarm", .path = "examples/swarm_demo.zig" },
        .{ .name = "improvement", .path = "examples/improvement_demo.zig" },
        .{ .name = "agent-runtime", .path = "examples/agent_runtime_demo.zig" },
        .{ .name = "rag", .path = "examples/rag_demo.zig" },
        .{ .name = "workflow-persistence", .path = "examples/workflow_persistence_demo.zig" },
    };

    inline for (examples) |ex| {
        const exe_obj = b.addExecutable(.{
            .name = ex.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(ex.path),
                .target = target,
                .optimize = optimize,
            }),
        });
        exe_obj.root_module.addImport("zaibase", lib_mod);
        b.installArtifact(exe_obj);
    }

    // ── Benchmark + binary-size gate ────────────────────────────────
    // Compiles a small benchmark program with ReleaseSmall, runs it and
    // enforces an upper bound on the resulting binary size.
    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bench.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
        }),
    });
    bench_exe.root_module.addImport("zaibase", lib_mod);
    const run_bench = b.addRunArtifact(bench_exe);

    const size_gate = b.addSystemCommand(&.{
        "sh",
        "-c",
        "set -e; size=$(wc -c < \"$1\"); limit=524288; " ++
            "echo \"release-small bench binary: $size bytes (size gate: $limit bytes)\"; " ++
            "if [ \"$size\" -gt \"$limit\" ]; then echo 'binary size gate failed' >&2; exit 1; fi",
        "sh",
    });
    size_gate.addFileArg(bench_exe.getEmittedBin());

    const bench_step = b.step("bench", "Run the ReleaseSmall benchmark and binary-size gate");
    bench_step.dependOn(&run_bench.step);
    bench_step.dependOn(&size_gate.step);

    // ── Format check ────────────────────────────────────────────────
    const fmt_step = b.step("fmt", "Check source formatting");
    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "examples", "tests" }),
        .check = true,
    });
    fmt_step.dependOn(&fmt.step);
}
