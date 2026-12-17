//! A five-day market. Should a second stall replace the storage shed?
const std = @import("std");
const geo = @import("geonomos");
const snap = geo.snapshot;
const schema = snap.Schema{ .name = "FAIR".*, .version = 1 };
const Allocator = std.mem.Allocator;
const demand = [_]u32{ 4, 7, 9, 6, 8 };
const Site = enum(u8) { stall, shed };
const Goal = geo.scenario.Challenge(1, 1, 0);
const Report = geo.analytics.Venue(5);
const News = geo.notices.History(8, 64);
const State = struct {
    cash: u64 = 100,
    sites: [2]Site = .{ .stall, .shed },
    books: Report = .{},
    goal: Goal = .{ .conditions = .{.{ .metric = 0, .test_value = .at_least, .threshold = 160 }}, .failures = .{}, .deadline = 5 },
};
fn quote(_: void, _: usize, old: Site, new: Site) !geo.construction.Price {
    if (old != .shed or new != .stall) return error.NoPermit;
    return .{ .cost = 24, .refund = 4 };
}

const Market = struct {
    state: State = .{},
    news: News = .{},
    fn expand(self: *Market, a: Allocator) !void {
        var plan = geo.construction.Project(Site).init(a);
        defer plan.deinit();
        const s = &self.state;
        try plan.stage(&s.sites, 1, .stall);
        const preview = plan.preview(0, &s.sites, s.cash, {}, quote);
        if (preview.reason) |err| return err;
        _ = try plan.commit(&s.sites, &s.cash, {}, quote);
        _ = try self.news.append(.{ .tick = 0, .text = "Second stall built" });
    }
    fn day(self: *Market) !void {
        const s = &self.state;
        const b = &s.books;
        if (b.closed >= demand.len) return error.Closed;
        const stalls: u32 = if (s.sites[1] == .stall) 2 else 1;
        const visits = demand[b.closed];
        const served = @min(4 * stalls, visits);
        try b.record(.{ .queue = visits });
        for (0..served) |_| try b.record(.{ .sale = .{ .customers = 1, .units = 1, .amount = 5 } });
        try b.record(.{ .refused = visits - served });
        try b.record(.{ .cost = 5 * stalls + served });
        const tick = try b.close();
        const r = b.period(tick).?;
        s.cash += r.revenue;
        s.cash -= r.cost;
        if (served < visits) _ = try self.news.append(.{ .tick = tick, .severity = .warning, .text = "Turned customers away" });
        if (try s.goal.observe(tick, .{@intCast(s.cash)})) |result| {
            const won = result.status == .won;
            _ = try self.news.append(.{ .tick = tick, .severity = if (won) .success else .alert, .text = if (won) "Cash goal reached" else "Cash goal missed" });
        }
    }
    fn save(self: *const Market, a: Allocator) ![]u8 {
        var out = try snap.Encoder.init(a, schema, 4096);
        defer out.deinit();
        try out.write(self.state);
        try self.news.write(&out);
        return out.finish();
    }
    fn load(data: []const u8) !Market {
        var in = try snap.Decoder.init(data, schema, 4096);
        const s = try in.read(State);
        try s.books.validate();
        try s.goal.validate();
        if (s.books.closed > demand.len or s.cash > 1000 or s.sites[0] != .stall) return error.InvalidMarket;
        const news = try News.restore(&in, s.books.closed);
        try in.finish();
        return .{ .state = s, .news = news };
    }
};
fn run(a: Allocator, expand: bool) !Market {
    var game = Market{};
    if (expand) try game.expand(a);
    for (0..2) |_| try game.day();
    game.news.markRead();
    const mid = try game.save(a);
    defer a.free(mid);
    var restored = try Market.load(mid);
    for (2..demand.len) |_| {
        try game.day();
        try restored.day();
    }
    const expected = try game.save(a);
    defer a.free(expected);
    const actual = try restored.save(a);
    defer a.free(actual);
    if (!std.mem.eql(u8, expected, actual)) return error.RestartMismatch;
    return restored;
}
const Records = geo.achievements.Book(4);
const market_id = 1;

pub fn main(init: std.process.Init) !void {
    // Both layouts belong to one player. The experiment uses a fixed day.
    var player = Records{};
    for ([_]bool{ false, true }) |expand| {
        const game = try run(init.gpa, expand);
        const result = game.state.goal.last;
        _ = try player.finish(market_id, 1, result, false, result.tick);
        const r = game.state.books.lifetime;
        std.debug.print("{s} | served {d} | refused {d} | operating profit ${d} | cash ${d} | {s}\n", .{ if (expand) "2 stalls" else "1 stall", r.customers, r.refused, r.profit(), game.state.cash, game.news.find(game.news.total).?.text() });
    }
    const record = player.find(market_id) orelse return error.MissingRecord;
    std.debug.print("Best winning time across both layouts | {d} days\n", .{record.best.?});
}
test "second stall covers its net build cost and wins on day five" {
    const t = std.testing;
    const one = try run(t.allocator, false);
    const two = try run(t.allocator, true);
    try t.expectEqual(155, one.state.cash);
    try t.expectEqual(162, two.state.cash);
    try t.expectEqual(geo.scenario.Status.lost, one.state.goal.last.status);
    try t.expectEqual(geo.scenario.Status.won, two.state.goal.last.status);
    try t.expectEqual(2, two.news.unread);
    var player = Records{};
    _ = try player.finish(market_id, 22, two.state.goal.last, false, two.state.goal.last.tick);
    _ = try player.finish(market_id, 23, one.state.goal.last, false, one.state.goal.last.tick);
    try t.expectEqual(5, player.find(market_id).?.best.?);
}
