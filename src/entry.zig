const std = @import("std");
const sexpr = @import("sexpr.zig");
const Node = sexpr.Node;
const Text = []const u8;
const Allocator = std.mem.Allocator;

/// 源文件没有 module 外壳：顶层写声明和可选尾随表达式。
/// 入口层把三种来源整理成模块树，后续的包解析和类型检查不再区分来源。
pub const Source = enum { module, script, expression };
pub const Program = struct { tree: Node, source: Source };

fn same(x: Text, y: Text) bool {
    return std.mem.eql(u8, x, y);
}

fn head(n: Node) ?Text {
    if (n.atom != null or n.children.len == 0) return null;
    return n.children[0].atom;
}

fn isForm(n: Node, name: Text) bool {
    const h = head(n) orelse return false;
    return same(h, name);
}

fn isDeclaration(n: Node) bool {
    return isForm(n, "fn") or isForm(n, "decl") or isForm(n, "type") or isForm(n, "errtype") or isForm(n, "import") or isForm(n, "tool");
}

fn atomNode(text: Text) Node {
    return .{ .atom = text, .children = &.{}, .offset = 0 };
}

fn listNode(a: Allocator, items: []const Node) !Node {
    return .{ .atom = null, .children = try a.dupe(Node, items), .offset = 0 };
}

/// 合成节点没有自己的文本位置，统一借用来源文件的 origin，诊断才不会缺少文件名。
fn stampOrigin(n: *Node, origin: Text) void {
    if (n.origin.len == 0) n.origin = origin;
    for (n.children) |*child| stampOrigin(child, origin);
}

fn fail(a: Allocator, diag: *Text, message: Text) error{InvalidSyntax} {
    diag.* = a.dupe(u8, message) catch message;
    return error.InvalidSyntax;
}

/// 语法错误的诊断带位置，和 packages 层保持一致。
fn syntaxFail(a: Allocator, origin: Text, source: Text, offset: usize, diag: *Text, message: Text) error{InvalidSyntax} {
    const line = 1 + std.mem.count(u8, source[0..offset], "\n");
    const column = if (std.mem.lastIndexOfScalar(u8, source[0..offset], '\n')) |n| offset - n else offset + 1;
    diag.* = std.fmt.allocPrint(a, "{s}:{d}:{d}: {s}", .{ origin, line, column, message }) catch message;
    return error.InvalidSyntax;
}

fn functionName(n: Node) ?Text {
    if ((!isForm(n, "fn") and !isForm(n, "decl")) or n.children.len < 2) return null;
    return n.children[1].atom;
}

fn moduleNameFromPath(origin: Text) Text {
    const base = if (std.mem.lastIndexOfScalar(u8, origin, '/')) |slash| origin[slash + 1 ..] else origin;
    const stem = if (std.mem.indexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
    if (!sexpr.identifier(stem)) return "main";
    return stem;
}

/// 把源文件统一成内部模块树。源文件没有 module 外壳：可选首部 (effects ...)
/// 是默认效果集，声明写在表达式之前；尾随表达式合成 start 函数体。
pub fn programTree(a: Allocator, origin: Text, source: Text, diag: *Text) !Program {
    diag.* = "";
    var detail: Text = "";
    const forms = sexpr.parseSequence(a, origin, source, &detail) catch |err| {
        diag.* = try std.fmt.allocPrint(a, "{s}: {s}", .{ origin, detail });
        return err;
    };
    for (forms) |form| if (isForm(form, "module"))
        return syntaxFail(a, origin, source, form.offset, diag, "module wrapper is not supported");
    return scriptTree(a, origin, source, forms, diag);
}

/// 可选的首部 (effects ...) 是默认效果集，作用于没有自己 effects 子句的函数声明。
/// 尾随表达式按顺序在合成的 start 函数体里求值，最后返回 0。
fn scriptTree(a: Allocator, origin: Text, source: Text, forms: []const Node, diag: *Text) !Program {
    var body = forms;
    var effects: ?Node = null;
    if (forms.len > 0 and isForm(forms[0], "effects")) {
        if (forms.len == 1) return syntaxFail(a, origin, source, forms[0].offset, diag, "source requires a declaration or expression after effects");
        effects = forms[0];
        body = forms[1..];
    }
    var declarations: std.ArrayList(Node) = .empty;
    var expressions: std.ArrayList(Node) = .empty;
    var declares_start = false;
    for (body) |form| {
        if (isDeclaration(form)) {
            if (expressions.items.len > 0) return syntaxFail(a, origin, source, form.offset, diag, "declaration after expression");
            if (functionName(form)) |name| {
                if (same(name, "start")) declares_start = true;
            }
            try declarations.append(a, try withEffects(a, form, effects));
        } else {
            try expressions.append(a, form);
        }
    }
    if (declares_start and expressions.items.len > 0)
        return syntaxFail(a, origin, source, expressions.items[0].offset, diag, "script declares start and also has trailing expressions");
    if (!declares_start and expressions.items.len > 0)
        try declarations.append(a, try startFn(a, effects, expressions.items));
    const is_script = effects != null or expressions.items.len > 0;
    var children: std.ArrayList(Node) = .empty;
    try children.append(a, atomNode("module"));
    try children.append(a, atomNode(if (is_script) "script" else moduleNameFromPath(origin)));
    try children.appendSlice(a, declarations.items);
    var out = try listNode(a, children.items);
    out.offset = if (expressions.items.len > 0) expressions.items[0].offset else if (body.len > 0) body[0].offset else 0;
    stampOrigin(&out, origin);
    return .{ .tree = out, .source = if (is_script) .script else .module };
}

/// 给缺少 effects 子句的函数补上脚本默认效果集。
fn withEffects(a: Allocator, form: Node, effects: ?Node) !Node {
    const set = effects orelse return form;
    if ((!isForm(form, "fn") and !isForm(form, "decl")) or form.children.len < 4) return form;
    for (form.children[4..]) |child| if (isForm(child, "effects")) return form;
    var items: std.ArrayList(Node) = .empty;
    try items.appendSlice(a, form.children[0..4]);
    try items.append(a, set);
    try items.appendSlice(a, form.children[4..]);
    var out = form;
    out.children = try items.toOwnedSlice(a);
    return out;
}

fn startFn(a: Allocator, effects: ?Node, expressions: []const Node) !Node {
    var items: std.ArrayList(Node) = .empty;
    try items.append(a, atomNode("fn"));
    try items.append(a, atomNode("start"));
    try items.append(a, try listNode(a, &.{}));
    try items.append(a, atomNode("i32"));
    if (effects) |set| try items.append(a, set);
    try items.appendSlice(a, expressions);
    // 末尾用 0 作为默认退出码；最后一条表达式本身发散时不再追加。
    if (!(expressions.len > 0 and isForm(expressions[expressions.len - 1], "return")))
        try items.append(a, atomNode("0"));
    var out = try listNode(a, items.items);
    out.offset = if (expressions.len > 0) expressions[0].offset else 0;
    return out;
}

/// 表达式入口：ruyi run --expr EXPR --effect NAME ...
/// 表达式本身是退出码，因此它处在函数体的末位，能接收 i32 期望类型。
/// 只想执行副作用时写成 (block (write_out "x") 0)。
pub fn expressionTree(a: Allocator, expression: Text, effects: []const Text, diag: *Text) !Program {
    diag.* = "";
    var detail: Text = "";
    const origin = "<expr>";
    const forms = sexpr.parseSequence(a, origin, expression, &detail) catch |err| {
        diag.* = try std.fmt.allocPrint(a, "{s}: {s}", .{ origin, detail });
        return err;
    };
    if (forms.len != 1) return fail(a, diag, "expression entry requires exactly one form");
    var clause: std.ArrayList(Node) = .empty;
    try clause.append(a, atomNode("effects"));
    for (effects) |name| try clause.append(a, atomNode(name));
    var items: std.ArrayList(Node) = .empty;
    try items.append(a, atomNode("fn"));
    try items.append(a, atomNode("start"));
    try items.append(a, try listNode(a, &.{}));
    try items.append(a, atomNode("i32"));
    if (effects.len > 0) try items.append(a, try listNode(a, clause.items));
    try items.append(a, forms[0]);
    var start = try listNode(a, items.items);
    start.offset = forms[0].offset;
    var out = try listNode(a, &.{ atomNode("module"), atomNode("expr"), start });
    out.offset = forms[0].offset;
    stampOrigin(&out, origin);
    return .{ .tree = out, .source = .expression };
}

fn render(a: Allocator, out: *std.ArrayList(u8), n: Node) Allocator.Error!void {
    if (n.atom) |text| return out.appendSlice(a, text);
    try out.append(a, '(');
    for (n.children, 0..) |child, i| {
        if (i > 0) try out.append(a, ' ');
        try render(a, out, child);
    }
    try out.append(a, ')');
}

fn flatten(a: Allocator, tree: Node) !Text {
    var out: std.ArrayList(u8) = .empty;
    try render(a, &out, tree);
    return out.toOwnedSlice(a);
}

test "declaration source is wrapped with a module name from its path" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const program = try programTree(arena.allocator(), "m.ruyi", "(fn start () i32 0)", &diag);
    try std.testing.expectEqual(Source.module, program.source);
    try std.testing.expectEqualStrings("(module m (fn start () i32 0))", try flatten(arena.allocator(), program.tree));
}

test "script declarations and trailing expressions become a start function" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const source =
        "(effects io.write)\n(fn twice ((x i32)) i32 (* x 2))\n(write_out \"hi\")\n(twice 3)";
    const program = try programTree(arena.allocator(), "s.ruyi", source, &diag);
    try std.testing.expectEqual(Source.script, program.source);
    try std.testing.expectEqualStrings(
        "(module script (fn twice ((x i32)) i32 (effects io.write) (* x 2)) (fn start () i32 (effects io.write) (write_out \"hi\") (twice 3) 0))",
        try flatten(arena.allocator(), program.tree),
    );
}

test "script keeps its own effects and start function" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const program = try programTree(arena.allocator(), "s.ruyi", "(fn start () i32 (effects clock.read) 4)", &diag);
    try std.testing.expectEqualStrings("(module s (fn start () i32 (effects clock.read) 4))", try flatten(arena.allocator(), program.tree));
}

test "script trailing return does not get a second value" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const program = try programTree(arena.allocator(), "s.ruyi", "(return 7)", &diag);
    try std.testing.expectEqualStrings("(module script (fn start () i32 (return 7)))", try flatten(arena.allocator(), program.tree));
}

test "script rejects declarations after expressions and mixed start" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    try std.testing.expectError(error.InvalidSyntax, programTree(arena.allocator(), "s.ruyi", "1 (fn f () i32 1)", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag, "declaration after expression") != null);
    try std.testing.expectError(error.InvalidSyntax, programTree(arena.allocator(), "s.ruyi", "(fn start () i32 1) 2", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag, "trailing expressions") != null);
    try std.testing.expectError(error.InvalidSyntax, programTree(arena.allocator(), "s.ruyi", "(effects io.write)", &diag));
}

test "script keeps forward declarations and applies default effects" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const source =
        "(effects io.write)\n(decl report () unit)\n(fn report () unit (match (write_out \"x\") (ok u ()) (err e ())))\n(fn start () i32 (report) 0)";
    const program = try programTree(arena.allocator(), "s.ruyi", source, &diag);
    try std.testing.expectEqualStrings(
        "(module script (decl report () unit (effects io.write)) (fn report () unit (effects io.write) (match (write_out \"x\") (ok u ()) (err e ()))) (fn start () i32 (effects io.write) (report) 0))",
        try flatten(arena.allocator(), program.tree),
    );
}

test "expression entry wraps the form with declared effects" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: Text = "";
    const program = try expressionTree(arena.allocator(), "(+ 1 2)", &.{}, &diag);
    try std.testing.expectEqual(Source.expression, program.source);
    try std.testing.expectEqualStrings("(module expr (fn start () i32 (+ 1 2)))", try flatten(arena.allocator(), program.tree));
    const effectful = try expressionTree(arena.allocator(), "(write_out \"x\")", &.{"io.write"}, &diag);
    try std.testing.expectEqualStrings("(module expr (fn start () i32 (effects io.write) (write_out \"x\")))", try flatten(arena.allocator(), effectful.tree));
}
