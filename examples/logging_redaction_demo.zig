const zaibase = @import("zaibase");

pub fn main() !void {
    // "pretty" also renders the fields, so the redaction is visible in the output.
    var sink = zaibase.ConsoleSink.init(.info, .pretty);
    var logger = zaibase.Logger.initWithOptions(sink.asLogSink(), .{
        .min_level = .info,
        // "strict" redacts explicitly sensitive fields and secret-looking keys.
        .redact_mode = .strict,
    });
    defer logger.deinit();

    logger.child("demo").info("redaction demo", &.{
        // Marked explicitly — always redacted, in every redact mode.
        zaibase.LogField.sensitiveString("project_root", "E:/secret/workspace"),
        // Detected by key name in "strict" mode.
        zaibase.LogField.string("api_key", "top-secret"),
        // Not a secret — logged verbatim.
        zaibase.LogField.string("model", "gpt-5"),
    });
}
