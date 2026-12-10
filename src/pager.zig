//! A small built-in pager for POSIX terminals.
//!
//! Hys renders its digest for a given terminal width. A plain `less` cannot
//! re-render that text when the window is resized, so this pager asks the
//! caller to render again at the new width and keeps the reader on the same
//! article. Each anchor is a byte offset where an article or section starts.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const codepointWidth = @import("formatter").getCodepointDisplayWidth;
pub const Anchor = @import("formatter").PagerAnchor;

pub const supported = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

pub const Renderer = struct {
    ctx: *anyopaque,
    /// Render the whole document for `width` columns into `text`, appending
    /// where each article and section starts to `anchors`.
    renderFn: *const fn (ctx: *anyopaque, width: usize, text: *std.array_list.Managed(u8), anchors: *std.ArrayList(Anchor)) anyerror!void,
};

pub const Error = error{NoTerminal};

var resized = std.atomic.Value(bool).init(false);

fn onWinch(_: posix.SIG) callconv(.c) void {
    resized.store(true, .release);
}

/// Signals that would otherwise kill Hys with the terminal still in raw mode
/// on the alternate screen. The pager loop notices the signal, restores the
/// terminal, and then `run` raises it again with the original action.
const termination_signals = [_]posix.SIG{ .TERM, .HUP, .INT, .QUIT };
var terminate_signal = std.atomic.Value(u32).init(0);

fn onTerminate(sig: posix.SIG) callconv(.c) void {
    terminate_signal.store(@intFromEnum(sig), .release);
}

const Line = struct {
    start: usize,
    end: usize,
    /// SGR and hyperlink state active at the start of the line, in `prefixes`.
    prefix_start: usize,
    prefix_end: usize,
    link_open: bool,
    /// The row's text without escape sequences, in `plain`.
    plain_start: usize,
    plain_end: usize,
};

const Document = struct {
    text: std.array_list.Managed(u8),
    anchors: std.ArrayList(Anchor) = .empty,
    lines: std.ArrayList(Line) = .empty,
    prefixes: std.ArrayList(u8) = .empty,
    /// The whole document without escape sequences, for searching. Rows the
    /// pager wraps join with nothing between them; the formatter's own line
    /// breaks stay as '\n', which a space in a search pattern matches.
    plain: std.ArrayList(u8) = .empty,
    /// Byte offset in `text` of each byte in `plain`.
    plain_map: std.ArrayList(usize) = .empty,
    /// Line index of each anchor.
    anchor_lines: std.ArrayList(usize) = .empty,

    fn init(allocator: std.mem.Allocator) Document {
        return .{ .text = std.array_list.Managed(u8).init(allocator) };
    }

    fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        self.text.deinit();
        self.anchors.deinit(allocator);
        self.lines.deinit(allocator);
        self.prefixes.deinit(allocator);
        self.plain.deinit(allocator);
        self.plain_map.deinit(allocator);
        self.anchor_lines.deinit(allocator);
    }

    fn render(self: *Document, allocator: std.mem.Allocator, renderer: Renderer, width: usize) !void {
        self.text.clearRetainingCapacity();
        self.anchors.clearRetainingCapacity();
        try renderer.renderFn(renderer.ctx, width, &self.text, &self.anchors);
        // The formatter ends its output with a newline; drop it so the
        // last line is not an empty phantom row.
        if (self.text.items.len > 0 and self.text.items[self.text.items.len - 1] == '\n') {
            _ = self.text.pop();
        }
        try self.index(allocator, width);
    }

    /// Split the text into screen rows: at each newline, and wherever a line
    /// is wider than `width` (a long URL, say). Each row records the
    /// escape-sequence state it starts with, so any row can be drawn alone.
    fn index(self: *Document, allocator: std.mem.Allocator, width: usize) !void {
        self.lines.clearRetainingCapacity();
        self.prefixes.clearRetainingCapacity();
        self.plain.clearRetainingCapacity();
        self.plain_map.clearRetainingCapacity();
        self.anchor_lines.clearRetainingCapacity();

        const text = self.text.items;
        var sgr: std.ArrayList(u8) = .empty;
        defer sgr.deinit(allocator);
        var link: ?[]const u8 = null;

        var row = try self.beginRow(allocator, 0, "", null);
        var col: usize = 0;
        var i: usize = 0;
        while (true) {
            if (i == text.len or text[i] == '\n') {
                try self.endRow(allocator, row, i);
                if (i == text.len) break;
                try self.plain.append(allocator, '\n');
                try self.plain_map.append(allocator, i);
                i += 1;
                row = try self.beginRow(allocator, i, sgr.items, link);
                col = 0;
                continue;
            }

            if (text[i] == 0x1b) {
                const seq_end = escapeEnd(text, i);
                const seq = text[i..seq_end];
                if (seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm') {
                    const params = seq[2 .. seq.len - 1];
                    if (params.len == 0 or std.mem.eql(u8, params, "0")) {
                        sgr.clearRetainingCapacity();
                    } else {
                        if (std.mem.startsWith(u8, params, "0;")) sgr.clearRetainingCapacity();
                        try sgr.appendSlice(allocator, seq);
                    }
                } else if (std.mem.startsWith(u8, seq, "\x1b]8;")) {
                    // OSC 8 hyperlink: "\x1b]8;params;URI" + terminator.
                    const body = seq[4..];
                    const semi = std.mem.findScalar(u8, body, ';') orelse body.len;
                    const uri_start = @min(semi + 1, body.len);
                    const term_len: usize = if (std.mem.endsWith(u8, body, "\x1b\\")) 2 else if (std.mem.endsWith(u8, body, "\x07")) 1 else 0;
                    const uri = body[uri_start .. body.len - @min(term_len, body.len - uri_start)];
                    link = if (uri.len == 0) null else seq;
                }
                i = seq_end;
                continue;
            }

            const len = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
            const char_width = if (std.unicode.utf8Decode(text[i .. i + len])) |cp| codepointWidth(cp) else |_| 1;
            if (col > 0 and col + char_width > width) {
                try self.endRow(allocator, row, i);
                row = try self.beginRow(allocator, i, sgr.items, link);
                col = 0;
            }
            for (i..i + len) |b| {
                try self.plain.append(allocator, text[b]);
                try self.plain_map.append(allocator, b);
            }
            col += char_width;
            i += len;
        }

        for (self.anchors.items) |anchor| {
            try self.anchor_lines.append(allocator, self.lineAt(anchor.offset));
        }
    }

    fn beginRow(self: *Document, allocator: std.mem.Allocator, start: usize, sgr: []const u8, link: ?[]const u8) !Line {
        const prefix_start = self.prefixes.items.len;
        try self.prefixes.appendSlice(allocator, sgr);
        if (link) |l| try self.prefixes.appendSlice(allocator, l);
        return .{
            .start = start,
            .end = start,
            .prefix_start = prefix_start,
            .prefix_end = self.prefixes.items.len,
            .link_open = link != null,
            .plain_start = self.plain.items.len,
            .plain_end = self.plain.items.len,
        };
    }

    fn endRow(self: *Document, allocator: std.mem.Allocator, row: Line, end: usize) !void {
        var done = row;
        done.end = end;
        done.plain_end = self.plain.items.len;
        try self.lines.append(allocator, done);
    }

    fn lineAt(self: *const Document, offset: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.lines.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lines.items[mid].start <= offset) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else lo - 1;
    }

    fn plainLine(self: *const Document, line: usize) []const u8 {
        const l = self.lines.items[line];
        return self.plain.items[l.plain_start..l.plain_end];
    }

    /// The row a position in `plain` is displayed on.
    fn rowOfPlain(self: *const Document, pos: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.lines.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lines.items[mid].plain_start <= pos) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else lo - 1;
    }

    /// Which section a line belongs to, and how far into that section it is.
    fn position(self: *const Document, line: usize) struct { anchor: ?usize, offset: usize, len: usize } {
        const al = self.anchor_lines.items;
        var k: ?usize = null;
        for (al, 0..) |start, idx| {
            if (start <= line) k = idx else break;
        }
        const anchor = k orelse return .{ .anchor = null, .offset = line, .len = if (al.len > 0) al[0] else self.lines.items.len };
        const start = al[anchor];
        const end = if (anchor + 1 < al.len) al[anchor + 1] else self.lines.items.len;
        return .{ .anchor = anchor, .offset = line - start, .len = @max(end - start, 1) };
    }

    fn sectionBounds(self: *const Document, anchor: ?usize) struct { start: usize, len: usize } {
        const al = self.anchor_lines.items;
        const a = anchor orelse return .{ .start = 0, .len = @max(if (al.len > 0) al[0] else self.lines.items.len, 1) };
        const start = al[a];
        const end = if (a + 1 < al.len) al[a + 1] else self.lines.items.len;
        return .{ .start = start, .len = @max(end - start, 1) };
    }
};

/// End index (exclusive) of the escape sequence starting at `i`.
fn escapeEnd(text: []const u8, i: usize) usize {
    if (i + 1 >= text.len) return text.len;
    switch (text[i + 1]) {
        '[' => {
            var j = i + 2;
            while (j < text.len) : (j += 1) {
                if (text[j] >= 0x40 and text[j] <= 0x7e) return j + 1;
            }
            return text.len;
        },
        ']' => {
            var j = i + 2;
            while (j < text.len) : (j += 1) {
                if (text[j] == 0x07) return j + 1;
                if (text[j] == 0x1b and j + 1 < text.len and text[j + 1] == '\\') return j + 2;
            }
            return text.len;
        },
        else => return i + 2,
    }
}

const Key = union(enum) {
    char: u8,
    up,
    down,
    page_up,
    page_down,
    home,
    end,
    escape,
};

const Mode = enum { normal, search_forward, search_backward, help };

/// A help line: the keys for one action and what it does, or a line of text.
const HelpEntry = struct { keys: []const []const u8 = &.{}, text: []const u8, heading: bool = false };

const help_entries = [_]HelpEntry{
    .{ .text = "Moving", .heading = true },
    .{ .keys = &.{ "j", "↓", "Enter" }, .text = "Down one line" },
    .{ .keys = &.{ "k", "↑" }, .text = "Up one line" },
    .{ .keys = &.{ "Space", "f", "PgDn" }, .text = "Down one screen" },
    .{ .keys = &.{ "b", "PgUp" }, .text = "Up one screen" },
    .{ .keys = &.{"d"}, .text = "Down half a screen" },
    .{ .keys = &.{"u"}, .text = "Up half a screen" },
    .{ .keys = &.{ "g", "Home" }, .text = "Go to the top" },
    .{ .keys = &.{ "G", "End" }, .text = "Go to the bottom" },
    .{ .text = "" },
    .{ .text = "Articles", .heading = true },
    .{ .keys = &.{"]"}, .text = "Next article" },
    .{ .keys = &.{"["}, .text = "Previous article" },
    .{ .keys = &.{"}"}, .text = "Next feed" },
    .{ .keys = &.{"{"}, .text = "Previous feed" },
    .{ .keys = &.{"o"}, .text = "Open the marked article in your browser" },
    .{ .text = "" },
    .{ .text = "Searching", .heading = true },
    .{ .keys = &.{"/word"}, .text = "Find the next place with this word" },
    .{ .keys = &.{"?word"}, .text = "Find the previous place with this word" },
    .{ .keys = &.{"n"}, .text = "Next match" },
    .{ .keys = &.{"N"}, .text = "Previous match" },
    .{ .text = "" },
    .{ .text = "Other", .heading = true },
    .{ .keys = &.{"q"}, .text = "Quit" },
    .{ .keys = &.{"h"}, .text = "Show this help" },
    .{ .text = "" },
    .{ .text = "Tip: type a number first to move that many lines, as in 10j." },
};

/// Column where the action text starts, after the keys.
const help_key_column = 20;

fn drawHelpEntry(f: *std.ArrayList(u8), a: std.mem.Allocator, entry: HelpEntry) !void {
    if (entry.keys.len == 0) {
        if (entry.heading) try f.appendSlice(a, "  \x1b[1;36m") else try f.appendSlice(a, "  ");
        try f.appendSlice(a, entry.text);
        try f.appendSlice(a, "\x1b[m");
        return;
    }
    try f.appendSlice(a, "    ");
    var width: usize = 4;
    for (entry.keys, 0..) |key, i| {
        if (i > 0) {
            try f.appendSlice(a, "\x1b[90m, \x1b[m");
            width += 2;
        }
        try f.print(a, "\x1b[1m{s}\x1b[m", .{key});
        width += std.unicode.utf8CountCodepoints(key) catch key.len;
    }
    for (width..@max(width + 2, help_key_column)) |_| try f.append(a, ' ');
    try f.appendSlice(a, entry.text);
}

const Pager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tty: c.fd_t,
    renderer: Renderer,
    doc: Document,
    width: usize = 80,
    height: usize = 24,
    top: usize = 0,
    mode: Mode = .normal,
    input: std.ArrayList(u8) = .empty,
    pattern: std.ArrayList(u8) = .empty,
    /// Every match of `pattern`, as sorted ranges in `doc.plain`.
    matches: std.ArrayList(Match) = .empty,
    last_forward: bool = true,
    last_match: ?usize = null,
    /// Number typed before a command, as in `10j`.
    count: ?usize = null,
    /// Page and half-page sizes set by `z`, `w`, `d` and `u` with a count.
    window: ?usize = null,
    half_window: ?usize = null,
    pending_z: bool = false,
    message: ?[]const u8 = null,
    message_buf: [512]u8 = undefined,
    /// The article chosen with `]` or `[`; when null, the current article
    /// follows the top of the screen.
    selected: ?usize = null,
    /// First help line shown, when the help is taller than the screen.
    help_top: usize = 0,
    frame: std.ArrayList(u8) = .empty,

    fn rows(self: *const Pager) usize {
        return if (self.height > 1) self.height - 1 else 1;
    }

    /// How far down the view can scroll. Past the point where the last line
    /// reaches the bottom, the view keeps going until the last article is at
    /// the top, so scrolling alone moves the marker through every article.
    fn maxTop(self: *const Pager) usize {
        const line_count = self.doc.lines.items.len;
        const last_page = line_count -| self.rows();
        var k = self.doc.anchors.items.len;
        while (k > 0) {
            k -= 1;
            if (self.doc.anchors.items[k].kind == .article) {
                return @max(last_page, @min(self.doc.anchor_lines.items[k], line_count -| 1));
            }
        }
        return last_page;
    }

    /// Whether the last line of the document is on screen.
    fn atEnd(self: *const Pager) bool {
        return self.top + self.rows() >= self.doc.lines.items.len;
    }

    fn scrollBy(self: *Pager, delta: isize) void {
        if (delta < 0) {
            self.top -|= @intCast(-delta);
        } else {
            self.top = @min(self.top + @as(usize, @intCast(delta)), self.maxTop());
        }
    }

    fn querySize(self: *Pager) void {
        var ws: posix.winsize = undefined;
        if (c.ioctl(self.tty, c.T.IOCGWINSZ, &ws) == 0 and ws.col > 0 and ws.row > 0) {
            self.width = ws.col;
            self.height = ws.row;
        }
    }

    fn handleResize(self: *Pager) !void {
        const old_width = self.width;
        self.querySize();
        if (self.width != old_width) {
            const pos = self.doc.position(self.top);
            const old_anchor_count = self.doc.anchor_lines.items.len;
            const old_line_count = self.doc.lines.items.len;
            try self.doc.render(self.allocator, self.renderer, self.width);
            try self.findMatches();
            self.last_match = null;
            if (self.doc.anchor_lines.items.len != old_anchor_count) self.selected = null;
            if (self.doc.anchor_lines.items.len == old_anchor_count) {
                const bounds = self.doc.sectionBounds(pos.anchor);
                self.top = bounds.start + @min(pos.offset * bounds.len / pos.len, bounds.len - 1);
            } else if (old_line_count > 0) {
                self.top = self.top * self.doc.lines.items.len / old_line_count;
            }
        }
        self.top = @min(self.top, self.maxTop());
    }

    fn write(self: *Pager, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = c.write(self.tty, rest.ptr, rest.len);
            if (n < 0) {
                if (posix.errno(n) == .INTR) continue;
                return;
            }
            rest = rest[@intCast(n)..];
        }
    }

    fn draw(self: *Pager) !void {
        const a = self.allocator;
        const f = &self.frame;
        f.clearRetainingCapacity();
        try f.appendSlice(a, "\x1b[?25l");

        const rows_n = self.rows();
        const marked_line: ?usize = if (self.currentArticle()) |k| self.doc.anchor_lines.items[k] else null;
        for (0..rows_n) |row| {
            try f.print(a, "\x1b[{d};1H", .{row + 1});
            if (self.mode == .help) {
                // A blank first line keeps the help off the top edge.
                const entry = self.help_top + row;
                if (entry >= 1 and entry - 1 < help_entries.len) try drawHelpEntry(f, a, help_entries[entry - 1]);
            } else {
                const idx = self.top + row;
                if (idx < self.doc.lines.items.len) try self.drawLine(idx, idx == marked_line);
            }
            try f.appendSlice(a, "\x1b[m\x1b[K");
        }

        try f.print(a, "\x1b[{d};1H\x1b[m", .{rows_n + 1});
        switch (self.mode) {
            .search_forward, .search_backward => {
                try f.append(a, if (self.mode == .search_forward) '/' else '?');
                try f.appendSlice(a, self.input.items);
            },
            .help => try f.appendSlice(a, if (self.helpMaxTop() > 0)
                "\x1b[7mj, k to scroll; any other key to go back\x1b[27m"
            else
                "\x1b[7mPress any key to go back\x1b[27m"),
            .normal => if (self.message) |msg| {
                try f.print(a, "\x1b[7m{s}\x1b[27m", .{msg});
            } else if (self.count) |n| {
                try f.print(a, ":{d}", .{n});
            } else if (self.atEnd()) {
                try f.appendSlice(a, "\x1b[7m(END)\x1b[27m");
            } else {
                try f.append(a, ':');
            },
        }
        try f.appendSlice(a, "\x1b[K\x1b[?25h");
        self.write(f.items);
    }

    fn drawLine(self: *Pager, idx: usize, marked: bool) !void {
        const a = self.allocator;
        const f = &self.frame;
        const doc = &self.doc;
        const line = doc.lines.items[idx];
        const prefix = doc.prefixes.items[line.prefix_start..line.prefix_end];
        var cursor = line.start;

        // Mark the current article by drawing over the space before its
        // number, then restore the colours the row starts with.
        var first_visible = line.start;
        while (first_visible < line.end and doc.text.items[first_visible] == 0x1b) {
            first_visible = escapeEnd(doc.text.items, first_visible);
        }
        if (marked and first_visible < line.end and doc.text.items[first_visible] == ' ') {
            try f.appendSlice(a, "\x1b[1;36m➤\x1b[m");
            try f.appendSlice(a, prefix);
            try f.appendSlice(a, doc.text.items[line.start..first_visible]);
            cursor = first_visible + 1;
        } else {
            try f.appendSlice(a, prefix);
        }

        // Highlight the parts of matches on this row with reverse video. A
        // match may start on an earlier row or continue on a later one.
        var m = self.firstMatchEndingAfter(line.plain_start);
        while (m < self.matches.items.len and self.matches.items[m].start < line.plain_end) : (m += 1) {
            const range = self.matches.items[m];
            var from = @max(range.start, line.plain_start);
            var to = @min(range.end, line.plain_end);
            // Where a match continues across rows, leave the indentation and
            // trailing spaces at the row edges unhighlighted.
            if (range.start < line.plain_start) {
                while (from < to and isSpace(doc.plain.items[from])) from += 1;
            }
            if (range.end > line.plain_end) {
                while (to > from and isSpace(doc.plain.items[to - 1])) to -= 1;
            }
            if (from >= to) continue;
            const s = @max(doc.plain_map.items[from], cursor);
            const e = doc.plain_map.items[to - 1] + 1;
            if (e <= s) continue;
            try f.appendSlice(a, doc.text.items[cursor..s]);
            try f.appendSlice(a, "\x1b[7m");
            try f.appendSlice(a, doc.text.items[s..e]);
            try f.appendSlice(a, "\x1b[27m");
            cursor = e;
        }
        try f.appendSlice(a, doc.text.items[cursor..line.end]);

        const link_open_at_end = if (idx + 1 < doc.lines.items.len) doc.lines.items[idx + 1].link_open else false;
        if (link_open_at_end) try f.appendSlice(a, "\x1b]8;;\x1b\\");
    }

    fn firstMatchEndingAfter(self: *const Pager, pos: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.matches.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.matches.items[mid].end <= pos) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Find every match of the pattern in the whole document. Matching the
    /// document rather than single rows keeps results the same at any width.
    fn findMatches(self: *Pager) !void {
        self.matches.clearRetainingCapacity();
        const needle = self.pattern.items;
        if (needle.len == 0) return;
        const ignore_case = !hasUpper(needle);
        const hay = self.doc.plain.items;
        var pos: usize = 0;
        while (pos < hay.len) {
            if (matchAt(hay, pos, needle, ignore_case)) |end| {
                try self.matches.append(self.allocator, .{ .start = pos, .end = end });
                pos = end;
            } else pos += 1;
        }
    }

    /// Move to the first match starting on or after row `from_line` (forward)
    /// or before it (backward).
    fn search(self: *Pager, forward: bool, from_line: usize) void {
        if (self.pattern.items.len == 0) return;
        const doc = &self.doc;
        var found: ?usize = null;
        if (forward) {
            for (self.matches.items) |range| {
                const row = doc.rowOfPlain(range.start);
                if (row >= from_line) {
                    found = row;
                    break;
                }
            }
        } else {
            var k = self.matches.items.len;
            while (k > 0) {
                k -= 1;
                const row = doc.rowOfPlain(self.matches.items[k].start);
                if (row < from_line) {
                    found = row;
                    break;
                }
            }
        }
        const row = found orelse {
            self.message = "Pattern not found";
            return;
        };
        self.last_match = row;
        self.top = @min(row, self.maxTop());
    }

    /// Where a repeated search starts: next to the previous match if it is
    /// still on screen, otherwise next to the top line, as less does.
    fn searchFrom(self: *const Pager, forward: bool) usize {
        const anchor = if (self.last_match) |m|
            (if (m >= self.top and m < self.top + self.rows()) m else self.top)
        else
            self.top;
        return if (forward) anchor + 1 else anchor;
    }

    fn setMessage(self: *Pager, comptime fmt: []const u8, args: anytype) void {
        self.message = std.fmt.bufPrint(&self.message_buf, fmt, args) catch
            self.message_buf[0..self.message_buf.len];
    }

    fn helpMaxTop(self: *const Pager) usize {
        return (help_entries.len + 1) -| self.rows();
    }

    /// The last anchor of `kind` that starts at or above `line`.
    fn anchorAtOrBefore(self: *const Pager, kind: Anchor.Kind, line: usize) ?usize {
        var found: ?usize = null;
        for (self.doc.anchors.items, self.doc.anchor_lines.items, 0..) |anchor, start, k| {
            if (start > line) break;
            if (anchor.kind == kind) found = k;
        }
        return found;
    }

    /// The article `o` opens and the marker shows: the one chosen with `]`
    /// or `[`, else the first one whose first line is still on screen. Once
    /// an article's first line scrolls off the top, the next one takes over.
    /// Past the last article's first line, it stays on the last article.
    fn currentArticle(self: *const Pager) ?usize {
        if (self.selected) |k| return k;
        for (self.doc.anchors.items, self.doc.anchor_lines.items, 0..) |anchor, start, k| {
            if (anchor.kind == .article and start >= self.top) return k;
        }
        return self.anchorAtOrBefore(.article, self.top);
    }

    /// Move to the next or previous article or feed, `count` times.
    fn jump(self: *Pager, kind: Anchor.Kind, forward: bool, count: usize) void {
        const anchors = self.doc.anchors.items;
        const lines = self.doc.anchor_lines.items;
        for (0..count) |_| {
            const ref = if (kind == .article) self.currentArticle() else self.anchorAtOrBefore(.feed, self.top);
            var target: ?usize = null;
            if (forward) {
                const from = if (ref) |r| r + 1 else 0;
                // With no reference, every anchor of this kind is below the
                // top of the screen, so the first one is next.
                for (anchors[from..], from..) |anchor, k| {
                    if (anchor.kind == kind) {
                        target = k;
                        break;
                    }
                }
            } else if (ref) |r| {
                if (self.selected == null and lines[r] < self.top) {
                    // Inside an article or feed: go back to its start first.
                    target = r;
                } else {
                    var k = r;
                    while (k > 0) {
                        k -= 1;
                        if (anchors[k].kind == kind) {
                            target = k;
                            break;
                        }
                    }
                }
            }
            const k = target orelse {
                self.message = if (kind == .article) "No more articles" else "No more feeds";
                return;
            };
            self.top = @min(lines[k], self.maxTop());
            self.selected = if (kind == .article) k else null;
        }
    }

    /// Open the current article's link in the browser, without waiting for it.
    fn openArticle(self: *Pager) void {
        const k = self.currentArticle() orelse {
            self.message = "No article to open";
            return;
        };
        const link = self.doc.anchors.items[k].link orelse {
            self.message = "This article has no link";
            return;
        };
        // Feed content is untrusted: only hand web links to the opener, so a
        // link can never be read as an option or a local file.
        if (!std.mem.startsWith(u8, link, "https://") and !std.mem.startsWith(u8, link, "http://")) {
            self.message = "Only web links can be opened";
            return;
        }
        const opener = if (builtin.os.tag == .macos) "open" else "xdg-open";
        // The shell starts the opener in the background and exits at once,
        // so the pager neither blocks nor leaves a process behind.
        var child = std.process.spawn(self.io, .{
            .argv = &.{ "/bin/sh", "-c", "command -v \"$0\" >/dev/null || exit 127; \"$0\" \"$1\" >/dev/null 2>&1 &", opener, link },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch {
            self.setMessage("Could not start {s}", .{opener});
            return;
        };
        const term = child.wait(self.io) catch {
            self.setMessage("Could not start {s}", .{opener});
            return;
        };
        if (term != .exited or term.exited != 0) {
            self.setMessage("Could not find {s} to open links", .{opener});
            return;
        }
        self.setMessage("Opening {s}", .{link});
    }

    /// Returns false when the pager should exit.
    fn handleKey(self: *Pager, key: Key) !bool {
        switch (self.mode) {
            .help => {
                const max = self.helpMaxTop();
                const page = self.rows();
                const scroll: ?isize = if (max == 0) null else switch (key) {
                    .down => 1,
                    .up => -1,
                    .page_down => @intCast(page),
                    .page_up => -@as(isize, @intCast(page)),
                    .char => |ch| switch (ch) {
                        'j', '\r', '\n' => 1,
                        'k' => -1,
                        ' ', 'f' => @intCast(page),
                        'b' => -@as(isize, @intCast(page)),
                        else => null,
                    },
                    else => null,
                };
                if (scroll) |delta| {
                    if (delta < 0) self.help_top -|= @intCast(-delta) else self.help_top = @min(self.help_top + @as(usize, @intCast(delta)), max);
                } else {
                    self.mode = .normal;
                }
                return true;
            },
            .search_forward, .search_backward => return self.handlePromptKey(key),
            .normal => {},
        }

        self.message = null;

        if (key == .char and key.char >= '0' and key.char <= '9') {
            self.count = @min((self.count orelse 0) * 10 + (key.char - '0'), 1_000_000);
            return true;
        }
        const count = self.count;
        self.count = null;

        const was_z = self.pending_z;
        self.pending_z = false;
        if (key == .char and key.char == 'Z') {
            if (was_z) return false;
            self.pending_z = true;
            return true;
        }

        const n: isize = @intCast(count orelse 1);
        const lines: isize = @intCast(count orelse self.rows());
        // Moving the view by any other means lets the marker follow the top.
        const top_before = self.top;
        defer if (self.top != top_before and !(key == .char and (key.char == ']' or key.char == '['))) {
            self.selected = null;
        };
        switch (key) {
            .down => self.scrollBy(n),
            .up => self.scrollBy(-n),
            .page_down => self.scrollBy(lines),
            .page_up => self.scrollBy(-lines),
            .home => self.top = 0,
            .end => self.top = self.maxTop(),
            .escape => {},
            .char => |ch| switch (ch) {
                'q', 'Q', 0x03 => return false,
                'j', 'e', '\r', '\n', 0x0e, 0x05 => self.scrollBy(n),
                'k', 'y', 0x10, 0x19, 0x0b => self.scrollBy(-n),
                ' ', 'f', 0x06, 0x16 => self.scrollBy(lines),
                'b', 0x02 => self.scrollBy(-lines),
                'z', 'w' => {
                    if (count) |size| self.window = @max(size, 1);
                    const page: isize = @intCast(self.window orelse self.rows());
                    self.scrollBy(if (ch == 'z') page else -page);
                },
                'd', 0x04, 'u', 0x15 => {
                    if (count) |size| self.half_window = @max(size, 1);
                    const half: isize = @intCast(self.half_window orelse @max(self.rows() / 2, 1));
                    self.scrollBy(if (ch == 'd' or ch == 0x04) half else -half);
                },
                'g', '<' => self.top = @min((count orelse 1) -| 1, self.maxTop()),
                'G', '>' => self.top = if (count) |line| @min(line -| 1, self.maxTop()) else self.maxTop(),
                '/' => {
                    self.mode = .search_forward;
                    self.input.clearRetainingCapacity();
                },
                '?' => {
                    self.mode = .search_backward;
                    self.input.clearRetainingCapacity();
                },
                'n', 'N' => {
                    const forward = if (ch == 'n') self.last_forward else !self.last_forward;
                    for (0..count orelse 1) |_| {
                        self.search(forward, self.searchFrom(forward));
                        if (self.message != null) break;
                    }
                },
                ']', '[' => self.jump(.article, ch == ']', count orelse 1),
                '}', '{' => self.jump(.feed, ch == '}', count orelse 1),
                'o' => self.openArticle(),
                'h', 'H' => {
                    self.mode = .help;
                    self.help_top = 0;
                },
                'r', 'R', 0x0c, 0x12 => {},
                else => {},
            },
        }
        return true;
    }

    fn handlePromptKey(self: *Pager, key: Key) !bool {
        const forward = self.mode == .search_forward;
        switch (key) {
            .escape => self.mode = .normal,
            .char => |ch| switch (ch) {
                0x03, 0x07 => self.mode = .normal,
                0x7f, 0x08 => {
                    if (self.input.items.len == 0) {
                        self.mode = .normal;
                    } else {
                        // Remove one UTF-8 codepoint.
                        var len = self.input.items.len - 1;
                        while (len > 0 and (self.input.items[len] & 0xc0) == 0x80) len -= 1;
                        self.input.shrinkRetainingCapacity(len);
                    }
                },
                '\r', '\n' => {
                    self.mode = .normal;
                    if (self.input.items.len > 0) {
                        self.pattern.clearRetainingCapacity();
                        try self.pattern.appendSlice(self.allocator, self.input.items);
                        try self.findMatches();
                    }
                    self.last_forward = forward;
                    self.message = null;
                    self.last_match = null;
                    self.search(forward, if (forward) self.top + 1 else self.top);
                },
                else => if (ch >= 0x20) try self.input.append(self.allocator, ch),
            },
            else => {},
        }
        return true;
    }
};

fn hasUpper(s: []const u8) bool {
    for (s) |ch| if (std.ascii.isUpper(ch)) return true;
    return false;
}

const Match = struct { start: usize, end: usize };

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n';
}

/// If `needle` matches `hay` at `pos`, return where the match ends. A run of
/// spaces in the needle matches any run of whitespace, including a line
/// break and the indentation after it.
fn matchAt(hay: []const u8, pos: usize, needle: []const u8, ignore_case: bool) ?usize {
    var h = pos;
    var n: usize = 0;
    while (n < needle.len) {
        if (isSpace(needle[n])) {
            while (n < needle.len and isSpace(needle[n])) n += 1;
            if (h >= hay.len or !isSpace(hay[h])) return null;
            while (h < hay.len and isSpace(hay[h])) h += 1;
        } else {
            if (h >= hay.len) return null;
            const same = if (ignore_case)
                std.ascii.toLower(hay[h]) == std.ascii.toLower(needle[n])
            else
                hay[h] == needle[n];
            if (!same) return null;
            h += 1;
            n += 1;
        }
    }
    return h;
}

/// Parse one key from `buf`, returning it and the number of bytes used, or
/// null when `buf` holds only the start of an escape sequence.
fn parseKey(buf: []const u8) ?struct { key: Key, len: usize } {
    if (buf[0] != 0x1b) return .{ .key = .{ .char = buf[0] }, .len = 1 };
    if (buf.len == 1) return null;
    if (buf[1] == 'O') {
        if (buf.len < 3) return null;
        return switch (buf[2]) {
            'A' => .{ .key = .up, .len = 3 },
            'B' => .{ .key = .down, .len = 3 },
            'H' => .{ .key = .home, .len = 3 },
            'F' => .{ .key = .end, .len = 3 },
            else => .{ .key = .escape, .len = 3 },
        };
    }
    if (buf[1] == 'v') return .{ .key = .page_up, .len = 2 };
    if (buf[1] != '[') return .{ .key = .escape, .len = 1 };
    var j: usize = 2;
    while (j < buf.len and !(buf[j] >= 0x40 and buf[j] <= 0x7e)) j += 1;
    if (j >= buf.len) return null;
    const params = buf[2..j];
    const key: Key = switch (buf[j]) {
        'A' => .up,
        'B' => .down,
        'H' => .home,
        'F' => .end,
        '~' => if (std.mem.eql(u8, params, "5"))
            .page_up
        else if (std.mem.eql(u8, params, "6"))
            .page_down
        else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7"))
            .home
        else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8"))
            .end
        else
            .escape,
        else => .escape,
    };
    return .{ .key = key, .len = j + 1 };
}

/// Show the rendered document in the terminal until the user quits.
/// Returns `error.NoTerminal` if there is no terminal to page in; the caller
/// should then print the text directly.
pub fn run(allocator: std.mem.Allocator, io: std.Io, renderer: Renderer) !void {
    if (!supported) return Error.NoTerminal;
    terminate_signal.store(0, .release);
    try runInTerminal(allocator, io, renderer);
    // The terminal is restored and the original handlers are back in place:
    // let a termination signal take its usual effect now.
    const sig = terminate_signal.swap(0, .acq_rel);
    if (sig != 0) _ = c.raise(@enumFromInt(sig));
}

fn runInTerminal(allocator: std.mem.Allocator, io: std.Io, renderer: Renderer) !void {
    const tty = c.open("/dev/tty", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (tty < 0) return Error.NoTerminal;
    defer _ = c.close(tty);

    // Install handlers before changing the terminal, so they are removed
    // only after the terminal has been restored.
    const winch: posix.Sigaction = .{
        .handler = .{ .handler = onWinch },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var old_winch: posix.Sigaction = undefined;
    posix.sigaction(.WINCH, &winch, &old_winch);
    defer posix.sigaction(.WINCH, &old_winch, null);
    resized.store(false, .release);

    const terminate: posix.Sigaction = .{
        .handler = .{ .handler = onTerminate },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var old_terminate: [termination_signals.len]posix.Sigaction = undefined;
    for (termination_signals, &old_terminate) |sig, *old| posix.sigaction(sig, &terminate, old);
    defer for (termination_signals, &old_terminate) |sig, *old| posix.sigaction(sig, old, null);

    const original = posix.tcgetattr(tty) catch return Error.NoTerminal;
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.IXON = false;
    raw.iflag.ICRNL = false;
    raw.cc[@intFromEnum(posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(posix.V.TIME)] = 0;
    posix.tcsetattr(tty, .FLUSH, raw) catch return Error.NoTerminal;
    defer posix.tcsetattr(tty, .FLUSH, original) catch {};

    var pager: Pager = .{
        .allocator = allocator,
        .io = io,
        .tty = tty,
        .renderer = renderer,
        .doc = Document.init(allocator),
    };
    defer {
        pager.doc.deinit(allocator);
        pager.input.deinit(allocator);
        pager.pattern.deinit(allocator);
        pager.matches.deinit(allocator);
        pager.frame.deinit(allocator);
    }

    // Alternate screen, and no autowrap: rows are already fitted to the width.
    // Application cursor keys and keypad, as less sets them: some terminals,
    // such as Apple Terminal, only turn the scroll wheel into arrow keys on
    // the alternate screen in this mode.
    pager.write("\x1b[?1049h\x1b[?7l\x1b[?1h\x1b=");
    defer pager.write("\x1b[m\x1b[?1l\x1b>\x1b[?7h\x1b[?25h\x1b[?1049l");

    pager.querySize();
    try pager.doc.render(allocator, renderer, pager.width);

    // Input bytes not yet parsed: the start of a key sequence whose remaining
    // bytes have not arrived yet.
    var buf: [64]u8 = undefined;
    var pending: usize = 0;
    var dirty = true;
    while (terminate_signal.load(.acquire) == 0) {
        if (resized.swap(false, .acq_rel)) {
            try pager.handleResize();
            dirty = true;
        }
        if (dirty) {
            try pager.draw();
            dirty = false;
        }

        var fds = [_]posix.pollfd{.{ .fd = tty, .events = posix.POLL.IN, .revents = 0 }};
        const ready = (posix.poll(&fds, if (pending > 0) escape_timeout_ms else 100) catch 0) > 0;
        if (!ready) {
            // Nothing followed a partial sequence in time: it was a lone ESC.
            if (pending > 0) {
                pending = 0;
                if (!try pager.handleKey(.escape)) return;
                dirty = true;
            }
            continue;
        }
        if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) return;

        const n = c.read(tty, buf[pending..].ptr, buf.len - pending);
        if (n <= 0) {
            if (n < 0 and posix.errno(n) == .INTR) continue;
            return;
        }
        const available = pending + @as(usize, @intCast(n));

        var used: usize = 0;
        while (used < available) {
            const parsed = parseKey(buf[used..available]) orelse {
                // Keep an incomplete sequence for the next read, unless it
                // already fills the buffer and so can never complete.
                if (used == 0 and available == buf.len) {
                    used = available;
                    if (!try pager.handleKey(.escape)) return;
                }
                break;
            };
            used += parsed.len;
            if (!try pager.handleKey(parsed.key)) return;
        }
        pending = available - used;
        std.mem.copyForwards(u8, buf[0..pending], buf[used..available]);
        dirty = true;
    }
}

/// How long to wait for the rest of a key sequence before reading a lone ESC.
const escape_timeout_ms = 50;

test "parseKey decodes arrows and page keys" {
    try std.testing.expectEqual(Key.up, parseKey("\x1b[A").?.key);
    try std.testing.expectEqual(Key.down, parseKey("\x1bOB").?.key);
    try std.testing.expectEqual(Key.page_down, parseKey("\x1b[6~").?.key);
    try std.testing.expectEqual(@as(usize, 4), parseKey("\x1b[5~j").?.len);
    try std.testing.expectEqual(Key{ .char = 'j' }, parseKey("j").?.key);
}

test "parseKey waits for the rest of a split sequence" {
    try std.testing.expectEqual(null, parseKey("\x1b"));
    try std.testing.expectEqual(null, parseKey("\x1b["));
    try std.testing.expectEqual(null, parseKey("\x1b[6"));
    try std.testing.expectEqual(null, parseKey("\x1bO"));
    // ESC followed by an ordinary key is a lone ESC, then that key.
    try std.testing.expectEqual(Key.escape, parseKey("\x1bj").?.key);
    try std.testing.expectEqual(@as(usize, 1), parseKey("\x1bj").?.len);
}

test "index carries colour and link state across lines" {
    const a = std.testing.allocator;
    var doc = Document.init(a);
    defer doc.deinit(a);
    try doc.text.appendSlice("\x1b[90mfirst\nsecond\x1b[0m\nthird \x1b]8;;http://x\x1b\\link\nrest\x1b]8;;\x1b\\");
    try doc.index(a, 80);

    try std.testing.expectEqual(@as(usize, 4), doc.lines.items.len);
    const l1 = doc.lines.items[1];
    try std.testing.expectEqualStrings("\x1b[90m", doc.prefixes.items[l1.prefix_start..l1.prefix_end]);
    const l2 = doc.lines.items[2];
    try std.testing.expectEqualStrings("", doc.prefixes.items[l2.prefix_start..l2.prefix_end]);
    try std.testing.expect(doc.lines.items[3].link_open);
    try std.testing.expectEqualStrings("third link", doc.plainLine(2));
}

test "index wraps rows wider than the screen and keeps the link open" {
    const a = std.testing.allocator;
    var doc = Document.init(a);
    defer doc.deinit(a);
    try doc.text.appendSlice("Link: \x1b[34mhttps://example.test/abcdefghij\x1b[0m\n界界界");
    try doc.index(a, 12);

    try std.testing.expectEqual(@as(usize, 5), doc.lines.items.len);
    try std.testing.expectEqualStrings("Link: https:", doc.plainLine(0));
    try std.testing.expectEqualStrings("//example.te", doc.plainLine(1));
    try std.testing.expectEqualStrings("st/abcdefghi", doc.plainLine(2));
    // The colour set on the first row carries into the wrapped rows.
    const l1 = doc.lines.items[1];
    try std.testing.expectEqualStrings("\x1b[34m", doc.prefixes.items[l1.prefix_start..l1.prefix_end]);
    try std.testing.expectEqualStrings("j", doc.plainLine(3));
    // Three wide characters take six columns and fit.
    try std.testing.expectEqualStrings("界界界", doc.plainLine(4));
}

test "parseKey reads ESC-v as page up" {
    try std.testing.expectEqual(Key.page_up, parseKey("\x1bv").?.key);
}

test "matchAt treats spaces as any whitespace and ignores row wraps" {
    const hay = "should rewrap cleanly\n     whenever the window";
    try std.testing.expectEqual(@as(?usize, 35), matchAt(hay, 14, "cleanly whenever", true));
    try std.testing.expectEqual(@as(?usize, null), matchAt(hay, 14, "Cleanly whenever", false));
    try std.testing.expectEqual(@as(?usize, null), matchAt(hay, 14, "cleanlywhenever", true));
}

test "index keeps logical text intact across wrapped rows" {
    const a = std.testing.allocator;
    var doc = Document.init(a);
    defer doc.deinit(a);
    try doc.text.appendSlice("abcdefgh\nij");
    try doc.index(a, 3);
    // "abc" "def" "gh" "ij": rows wrap, but plain text is continuous.
    try std.testing.expectEqualStrings("abcdefgh\nij", doc.plain.items);
    try std.testing.expectEqual(@as(usize, 1), doc.rowOfPlain(4));
    try std.testing.expectEqual(@as(usize, 3), doc.rowOfPlain(9));
}
