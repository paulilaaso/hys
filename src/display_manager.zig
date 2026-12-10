const std = @import("std");
const builtin = @import("builtin");
const types = @import("types");
const Formatter = @import("formatter").Formatter;
const PagerAnchor = @import("formatter").PagerAnchor;
const Config = @import("config");
const pager = @import("pager");

/// One call that wrote to the output buffer, kept so the built-in pager can
/// render the same output again at a new terminal width.
const RenderOp = union(enum) {
    header: []const u8,
    digest_header: struct { title: []const u8, timestamp: i64, days_ago: ?i32 },
    info: []const u8,
    err: []const u8,
    success: []const u8,
    warning: []const u8,
    group_header: []const u8,
    feed_header: struct { name: []const u8, indent: usize },
    feed_items: []types.RssItem,
};

pub const DisplayManager = struct {
    allocator: std.mem.Allocator,
    formatter: Formatter,
    output_buffer: ?*std.array_list.Managed(u8),
    use_pager_streaming: bool = false,
    pager_mode: bool = false,
    /// Calls recorded since the buffer was last cleared, owned by `render_arena`.
    render_ops: std.ArrayList(RenderOp) = .empty,
    render_arena: std.heap.ArenaAllocator,
    stdout: *std.Io.Writer,
    io: std.Io,
    environ_map: *std.process.Environ.Map,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map, config_display: types.DisplayConfig, stdout: *std.Io.Writer) !DisplayManager {
        const output_buffer = try allocator.create(std.array_list.Managed(u8));
        output_buffer.* = std.array_list.Managed(u8).init(allocator);

        var dm: DisplayManager = undefined;
        dm.allocator = allocator;
        dm.output_buffer = output_buffer;
        dm.use_pager_streaming = false;
        dm.pager_mode = config_display.pagerMode;
        dm.render_ops = .empty;
        dm.render_arena = std.heap.ArenaAllocator.init(allocator);
        dm.stdout = stdout;
        dm.io = io;
        dm.environ_map = environ_map;

        dm.formatter = Formatter.initWithBuffer(allocator, io, environ_map, config_display, output_buffer);

        return dm;
    }

    pub fn deinit(self: *DisplayManager) void {
        self.render_arena.deinit();
        if (self.output_buffer) |buf| {
            buf.deinit();
            self.allocator.destroy(buf);
        }
    }

    pub fn printHeader(self: *DisplayManager, title: []const u8) void {
        self.record(.{ .header = self.dupe(title) });
        self.formatter.printHeader(title);
    }

    pub fn printHysDigestHeader(self: *DisplayManager, group_name: []const u8, timestamp: i64, days_ago: ?i32) void {
        self.record(.{ .digest_header = .{ .title = self.dupe(group_name), .timestamp = timestamp, .days_ago = days_ago } });
        self.formatter.printHysDigestHeader(group_name, timestamp, days_ago);
    }

    pub fn printInfo(self: *DisplayManager, msg: []const u8) void {
        self.record(.{ .info = self.dupe(msg) });
        self.formatter.printInfo(msg);
    }

    pub fn printError(self: *DisplayManager, msg: []const u8) void {
        self.record(.{ .err = self.dupe(msg) });
        self.formatter.printError(msg);
    }

    pub fn printSuccess(self: *DisplayManager, msg: []const u8) void {
        self.record(.{ .success = self.dupe(msg) });
        self.formatter.printSuccess(msg);
    }

    pub fn printWarning(self: *DisplayManager, msg: []const u8) void {
        self.record(.{ .warning = self.dupe(msg) });
        self.formatter.printWarning(msg);
    }

    pub fn printGroupHeader(self: *DisplayManager, name: []const u8) void {
        self.record(.{ .group_header = self.dupe(name) });
        self.formatter.printGroupHeader(name);
    }

    pub fn printFeedHeader(self: *DisplayManager, name: []const u8) void {
        self.printFeedHeaderIndented(name, 0);
    }

    pub fn printFeedHeaderIndented(self: *DisplayManager, name: []const u8, indent: usize) void {
        self.record(.{ .feed_header = .{ .name = self.dupe(name), .indent = indent } });
        self.formatter.printFeedHeader(name, indent);
    }

    pub fn printFeedItems(self: *DisplayManager, items: []types.RssItem) void {
        if (self.pager_mode) {
            if (self.copyItems(items)) |copy| self.record(.{ .feed_items = copy });
        }
        self.formatter.printFeedItems(items);
    }

    fn record(self: *DisplayManager, op: RenderOp) void {
        if (!self.pager_mode) return;
        self.render_ops.append(self.render_arena.allocator(), op) catch {};
    }

    fn dupe(self: *DisplayManager, text: []const u8) []const u8 {
        if (!self.pager_mode) return text;
        return self.render_arena.allocator().dupe(u8, text) catch text;
    }

    /// Deep-copy items: callers reuse and free their item lists before the
    /// pager may need to render them again.
    fn copyItems(self: *DisplayManager, items: []const types.RssItem) ?[]types.RssItem {
        const a = self.render_arena.allocator();
        const copy = a.alloc(types.RssItem, items.len) catch return null;
        for (items, copy) |item, *dst| {
            dst.* = item;
            inline for (.{ "title", "description", "link", "pubDate", "guid", "feedName", "groupName", "groupDisplayName" }) |field| {
                if (@field(item, field)) |text| @field(dst, field) = a.dupe(u8, text) catch return null;
            }
        }
        return copy;
    }

    /// Replay the recorded output at `width` columns, for the built-in pager.
    fn renderForPager(ctx: *anyopaque, width: usize, text: *std.array_list.Managed(u8), anchors: *std.ArrayList(PagerAnchor)) anyerror!void {
        const self: *DisplayManager = @ptrCast(@alignCast(ctx));
        const fmt = &self.formatter;

        const saved_buffer = fmt.buffer;
        const saved_width = fmt.terminal_width;
        defer {
            fmt.buffer = saved_buffer;
            fmt.terminal_width = saved_width;
            fmt.item_anchors = null;
        }
        fmt.buffer = text;
        fmt.terminal_width = width;
        fmt.item_anchors = anchors;

        for (self.render_ops.items) |op| {
            try anchors.append(self.allocator, .{
                .offset = text.items.len,
                .kind = switch (op) {
                    .group_header, .feed_header => .feed,
                    else => .other,
                },
            });
            switch (op) {
                .header => |title| fmt.printHeader(title),
                .digest_header => |h| fmt.printHysDigestHeader(h.title, h.timestamp, h.days_ago),
                .info => |msg| fmt.printInfo(msg),
                .err => |msg| fmt.printError(msg),
                .success => |msg| fmt.printSuccess(msg),
                .warning => |msg| fmt.printWarning(msg),
                .group_header => |name| fmt.printGroupHeader(name),
                .feed_header => |h| fmt.printFeedHeader(h.name, h.indent),
                .feed_items => |items| fmt.printFeedItems(items),
            }
        }
    }

    pub fn flush(self: *DisplayManager) !void {
        // If we have pager buffer, pipe it to less
        if (self.output_buffer) |buf| {
            if (buf.items.len > 0) {
                try self.pipeToLess();
            }
        }
        // Direct stdout write doesn't need flushing
    }

    pub fn renderFeedsToBuffer(self: *DisplayManager, items: []const types.RssItem) !void {
        // Determine if we need to show group headers (if items belong to different groups)
        const show_group_headers = blk: {
            if (items.len == 0) break :blk false;
            const first = items[0].groupName orelse "";
            const last = items[items.len - 1].groupName orelse "";
            break :blk !std.mem.eql(u8, first, last);
        };

        var current_group: ?[]const u8 = null;
        var current_feed: ?[]const u8 = null;

        var batch = std.array_list.Managed(types.RssItem).init(self.allocator);
        defer batch.deinit();

        for (items) |item| {
            const feed_name = item.feedName orelse "Unknown Feed";
            const group_name = item.groupName orelse "main";

            // Check for Group Change
            if (show_group_headers) {
                if (current_group == null or !std.mem.eql(u8, current_group.?, group_name)) {
                    // Flush previous feed batch if exists
                    if (current_feed != null) {
                        const indent: usize = if (show_group_headers) 1 else 0;
                        self.printFeedHeaderIndented(current_feed.?, indent);
                        self.printFeedItems(batch.items);
                        batch.clearRetainingCapacity();
                    }

                    const group_display_name = item.groupDisplayName orelse group_name;
                    self.printGroupHeader(group_display_name);
                    current_group = group_name;
                    current_feed = null; // Force feed header print for new group
                }
            }

            // Check for Feed Change
            if (current_feed == null or !std.mem.eql(u8, current_feed.?, feed_name)) {
                if (current_feed != null) {
                    const indent: usize = if (show_group_headers) 1 else 0;
                    self.printFeedHeaderIndented(current_feed.?, indent);
                    self.printFeedItems(batch.items);
                    batch.clearRetainingCapacity();
                }
                current_feed = feed_name;
            }

            try batch.append(item);
        }

        // Flush final batch
        if (current_feed) |name| {
            const indent: usize = if (show_group_headers) 1 else 0;
            self.printFeedHeaderIndented(name, indent);
            self.printFeedItems(batch.items);
        }
    }

    pub fn printCachedItems(self: *DisplayManager, items: []const types.RssItem) !void {
        // Determine if we need to show group headers (if items belong to different groups)
        const show_group_headers = blk: {
            if (items.len == 0) break :blk false;
            const first = items[0].groupName orelse "";
            const last = items[items.len - 1].groupName orelse "";
            break :blk !std.mem.eql(u8, first, last);
        };

        var current_group: ?[]const u8 = null;
        var current_feed: ?[]const u8 = null;

        var current_feed_items = std.array_list.Managed(types.RssItem).init(self.allocator);
        defer current_feed_items.deinit();

        for (items) |item| {
            const feed_name = item.feedName orelse "Unknown Feed";
            const group_name = item.groupName orelse "main";

            // Group Change Logic
            if (show_group_headers) {
                if (current_group == null or !std.mem.eql(u8, current_group.?, group_name)) {
                    // Flush previous feed
                    if (current_feed != null) {
                        const indent: usize = if (show_group_headers) 1 else 0;
                        self.printFeedHeaderIndented(current_feed.?, indent);
                        self.printFeedItems(current_feed_items.items);
                        current_feed_items.clearRetainingCapacity();
                    }

                    const group_display_name = item.groupDisplayName orelse group_name;
                    self.printGroupHeader(group_display_name);
                    current_group = group_name;
                    current_feed = null;
                }
            }

            // Feed Change Logic
            if (current_feed == null or !std.mem.eql(u8, current_feed.?, feed_name)) {
                if (current_feed != null) {
                    const indent: usize = if (show_group_headers) 1 else 0;
                    self.printFeedHeaderIndented(current_feed.?, indent);
                    self.printFeedItems(current_feed_items.items);
                    current_feed_items.clearRetainingCapacity();
                }
                current_feed = feed_name;
            }

            try current_feed_items.append(item);
        }

        // Flush last feed
        if (current_feed) |feed_name| {
            const indent: usize = if (show_group_headers) 1 else 0;
            self.printFeedHeaderIndented(feed_name, indent);
            self.printFeedItems(current_feed_items.items);
        }
    }

    /// Show the buffered output in a pager: the built-in one on POSIX systems,
    /// `less` elsewhere. Prints directly when pager mode is off.
    pub fn pipeToLess(self: *DisplayManager) !void {
        if (self.output_buffer) |buf| {
            // If pager mode is disabled, just print directly to stdout
            if (!self.pager_mode) {
                try self.stdout.writeAll(buf.items);
                buf.clearRetainingCapacity();
                return;
            }

            if (pager.supported) {
                defer self.clearBuffer();
                const is_tty = std.Io.File.stdout().isTty(self.io) catch false;
                if (!is_tty) return self.stdout.writeAll(buf.items);
                // Anything already written to stdout must appear before the pager.
                try self.stdout.flush();
                pager.run(self.allocator, self.io, .{ .ctx = self, .renderFn = renderForPager }) catch |err| switch (err) {
                    error.NoTerminal => try self.stdout.writeAll(buf.items),
                    else => return err,
                };
                return;
            }

            const pager_cmd: []const u8 = "less";
            var argv = [_][]const u8{ pager_cmd, "-R", "-Q" };

            if (builtin.os.tag == .windows) {
                // Check if 'less' exists, otherwise fall back to direct print (not 'more')
                // 'more' destroys ANSI codes on Windows
                const exit_code = std.process.run(self.allocator, self.io, .{
                    .argv = &[_][]const u8{ "where", "less" },
                }) catch {
                    // 'where' command failed or less not found, fallback to stdout
                    try self.stdout.writeAll(buf.items);
                    buf.clearRetainingCapacity();
                    return;
                };
                defer self.allocator.free(exit_code.stdout);
                defer self.allocator.free(exit_code.stderr);

                if (exit_code.term != .exited or exit_code.term.exited != 0) {
                    // less not found, print directly
                    try self.stdout.writeAll(buf.items);
                    buf.clearRetainingCapacity();
                    return;
                }
                // If we are here, 'less' is in PATH on Windows (e.g., via Git Bash or Chocolatey)
            }

            // Set LESS_TERMCAP_vb to inhibit visual bell on both old and new versions of less
            var env_map = try self.environ_map.clone(self.allocator);
            defer env_map.deinit();
            try env_map.put("LESS_TERMCAP_vb", "\x1B[s");

            var child = std.process.spawn(self.io, .{
                .argv = &argv,
                .stdin = .pipe,
                .environ_map = &env_map,
            }) catch {
                // Fallback: just print if pager fails
                try self.stdout.writeAll(buf.items);
                buf.clearRetainingCapacity();
                return;
            };
            defer child.kill(self.io);

            if (child.stdin) |*stdin| {
                defer {
                    stdin.close(self.io);
                    child.stdin = null;
                }
                stdin.writeStreamingAll(self.io, buf.items) catch |err| {
                    if (err != error.BrokenPipe) {
                        return err;
                    }
                };
            }
            _ = try child.wait(self.io);
            // Clear buffer after successful pipe to prevent duplicate calls from flush()
            buf.clearRetainingCapacity();
        }
        // For streaming mode, pager is already running and we've written to it
    }

    pub fn clearBuffer(self: *DisplayManager) void {
        if (self.output_buffer) |buf| {
            buf.clearRetainingCapacity();
        }
        self.render_ops = .empty;
        _ = self.render_arena.reset(.retain_capacity);
    }

    pub fn getBufferItems(self: *DisplayManager) ?[]const u8 {
        if (self.output_buffer) |buf| {
            return buf.items;
        }
        return null;
    }
};
