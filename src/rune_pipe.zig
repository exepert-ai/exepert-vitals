//! Stub: Rune's inspector named pipe.
//!
//! Rune builds of EXEPERT Desktop will expose frame timing (p50/p95/p99.5),
//! per-stage times, heap and allocations per frame through the framework's
//! inspector pipe. Its wire format is not fixed yet, so this module only
//! names the pipe and reports that it is not connected. When the format
//! lands, `connect` opens `\\.\pipe\<name>`, and `poll` fills a `Frames`
//! the sampler adds to each snapshot, like the GPUI frame trace.

const std = @import("std");

/// Default pipe name a Rune build is expected to serve.
pub const default_pipe = "\\\\.\\pipe\\rune-inspector";

pub const Frames = struct {
    p50_ms: f64 = 0,
    p95_ms: f64 = 0,
    p995_ms: f64 = 0,
    heap_bytes: u64 = 0,
    allocs_per_frame: f64 = 0,
};

pub const Status = enum { not_implemented };

pub const Client = struct {
    pub fn poll(_: *Client) ?Frames {
        return null;
    }
};

/// Not implemented yet: always says so, and never opens the pipe.
pub fn connect(name: []const u8) error{NotImplemented}!Client {
    _ = name;
    return error.NotImplemented;
}

pub fn status() Status {
    return .not_implemented;
}

test "the Rune inspector pipe is a stub until its format is fixed" {
    try std.testing.expectError(error.NotImplemented, connect(default_pipe));
    try std.testing.expectEqual(Status.not_implemented, status());
}
