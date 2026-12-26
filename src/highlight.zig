//! Small syntax highlighter for fenced code blocks.
//!
//! Highlighting is token classification only; the layout picks terminal
//! palette colors from the token kinds. Every language shares one scanner so
//! the cost is a single pass over the block.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;
const StaticStringMap = std.StaticStringMap;
const testing = std.testing;

pub const Kind = enum {
    keyword,
    string,
    number,
    comment,
    type_name,
    function,
    attribute,
    constant,
    diff_add,
    diff_del,
    diff_hunk,
    diff_meta,
};

pub const Token = struct {
    start: u32,
    end: u32,
    kind: Kind,
};

pub const Language = enum {
    plain,
    zig,
    rust,
    go,
    python,
    javascript,
    typescript,
    json,
    bash,
    yaml,
    toml,
    c,
    cpp,
    sql,
    html,
    css,
    diff,
    markdown,
    nix,
    lua,
    java,
    ruby,
    dockerfile,

    pub fn fromInfo(info: ?[]const u8) Language {
        const raw = info orelse return .plain;
        var trimmed = mem.trim(u8, raw, " \t");
        if (trimmed.len > 0 and (trimmed[0] == '{' or trimmed[0] == '.')) {
            trimmed = mem.trim(u8, trimmed, "{}");
            trimmed = mem.trimStart(u8, trimmed, ".");
        }
        const name = blk: {
            var end: usize = 0;
            while (end < trimmed.len) : (end += 1) {
                const c = trimmed[end];
                if (ascii.isWhitespace(c) or c == ',') break;
            }
            break :blk trimmed[0..end];
        };
        if (name.len == 0) return .plain;
        var lower: [24]u8 = undefined;
        if (name.len > lower.len) return .plain;
        for (name, 0..) |c, i| lower[i] = ascii.toLower(c);
        const key = lower[0..name.len];
        const aliases = StaticStringMap(Language).initComptime(.{
            .{ "zig", .zig },
            .{ "zon", .zig },
            .{ "rs", .rust },
            .{ "rust", .rust },
            .{ "go", .go },
            .{ "golang", .go },
            .{ "py", .python },
            .{ "python", .python },
            .{ "js", .javascript },
            .{ "javascript", .javascript },
            .{ "jsx", .javascript },
            .{ "mjs", .javascript },
            .{ "ts", .typescript },
            .{ "typescript", .typescript },
            .{ "tsx", .typescript },
            .{ "json", .json },
            .{ "jsonc", .json },
            .{ "sh", .bash },
            .{ "bash", .bash },
            .{ "zsh", .bash },
            .{ "shell", .bash },
            .{ "console", .bash },
            .{ "yml", .yaml },
            .{ "yaml", .yaml },
            .{ "toml", .toml },
            .{ "c", .c },
            .{ "h", .c },
            .{ "cc", .cpp },
            .{ "cpp", .cpp },
            .{ "cxx", .cpp },
            .{ "c++", .cpp },
            .{ "sql", .sql },
            .{ "postgres", .sql },
            .{ "psql", .sql },
            .{ "html", .html },
            .{ "htm", .html },
            .{ "xml", .html },
            .{ "svg", .html },
            .{ "css", .css },
            .{ "scss", .css },
            .{ "diff", .diff },
            .{ "patch", .diff },
            .{ "md", .markdown },
            .{ "markdown", .markdown },
            .{ "nix", .nix },
            .{ "lua", .lua },
            .{ "java", .java },
            .{ "rb", .ruby },
            .{ "ruby", .ruby },
            .{ "dockerfile", .dockerfile },
            .{ "docker", .dockerfile },
        });
        return aliases.get(key) orelse .plain;
    }
};

const Words = StaticStringMap(Kind);

fn words(
    comptime kw: []const []const u8,
    comptime types: []const []const u8,
    comptime consts: []const []const u8,
) Words {
    comptime {
        const total = kw.len + types.len + consts.len;
        var entries: [total]struct { []const u8, Kind } = undefined;
        var n: usize = 0;
        for (kw) |w| {
            entries[n] = .{ w, .keyword };
            n += 1;
        }
        for (types) |w| {
            entries[n] = .{ w, .type_name };
            n += 1;
        }
        for (consts) |w| {
            entries[n] = .{ w, .constant };
            n += 1;
        }
        return Words.initComptime(entries);
    }
}

const zig_words = words(
    &.{
        "const",
        "var",
        "fn",
        "pub",
        "comptime",
        "struct",
        "enum",
        "union",
        "error",
        "if",
        "else",
        "switch",
        "while",
        "for",
        "break",
        "continue",
        "return",
        "defer",
        "errdefer",
        "try",
        "catch",
        "orelse",
        "and",
        "or",
        "as",
        "async",
        "await",
        "suspend",
        "resume",
        "align",
        "extern",
        "export",
        "packed",
        "inline",
        "noinline",
        "callconv",
        "volatile",
        "allowzero",
        "anytype",
        "anyframe",
        "opaque",
        "test",
        "unreachable",
        "threadlocal",
        "usingnamespace",
        "linksection",
        "addrspace",
    },
    &.{
        "u8",
        "u16",
        "u32",
        "u64",
        "u128",
        "i8",
        "i16",
        "i32",
        "i64",
        "i128",
        "usize",
        "isize",
        "f16",
        "f32",
        "f64",
        "f80",
        "f128",
        "bool",
        "void",
        "anyopaque",
        "noreturn",
        "type",
        "comptime_int",
        "comptime_float",
        "c_char",
        "c_int",
        "c_uint",
        "c_long",
        "c_ulong",
        "Self",
    },
    &.{ "true", "false", "null", "undefined" },
);

const rust_words = words(
    &.{
        "as",
        "async",
        "await",
        "break",
        "const",
        "continue",
        "crate",
        "dyn",
        "else",
        "enum",
        "extern",
        "fn",
        "for",
        "if",
        "impl",
        "in",
        "let",
        "loop",
        "match",
        "mod",
        "move",
        "mut",
        "pub",
        "ref",
        "return",
        "static",
        "struct",
        "super",
        "trait",
        "type",
        "unsafe",
        "use",
        "where",
        "while",
        "yield",
        "macro",
        "union",
        "unsized",
        "virtual",
    },
    &.{
        "u8",
        "u16",
        "u32",
        "u64",
        "u128",
        "usize",
        "i8",
        "i16",
        "i32",
        "i64",
        "i128",
        "isize",
        "f32",
        "f64",
        "bool",
        "char",
        "str",
        "String",
        "Vec",
        "Option",
        "Result",
        "Box",
        "Self",
        "Rc",
        "Arc",
    },
    &.{
        "true",
        "false",
        "self",
        "Self",
        "None",
        "Some",
        "Ok",
        "Err",
    },
);

const go_words = words(
    &.{
        "break",
        "default",
        "func",
        "interface",
        "select",
        "case",
        "defer",
        "go",
        "map",
        "struct",
        "chan",
        "else",
        "goto",
        "package",
        "switch",
        "const",
        "fallthrough",
        "if",
        "range",
        "type",
        "continue",
        "for",
        "import",
        "return",
        "var",
    },
    &.{
        "string",
        "int",
        "int8",
        "int16",
        "int32",
        "int64",
        "uint",
        "uint8",
        "uint16",
        "uint32",
        "uint64",
        "uintptr",
        "byte",
        "rune",
        "float32",
        "float64",
        "complex64",
        "complex128",
        "bool",
        "error",
        "any",
        "nil",
    },
    &.{ "true", "false", "iota" },
);

const python_words = words(
    &.{
        "and",
        "as",
        "assert",
        "async",
        "await",
        "break",
        "class",
        "continue",
        "def",
        "del",
        "elif",
        "else",
        "except",
        "finally",
        "for",
        "from",
        "global",
        "if",
        "import",
        "in",
        "is",
        "lambda",
        "nonlocal",
        "not",
        "or",
        "pass",
        "raise",
        "return",
        "try",
        "while",
        "with",
        "yield",
        "match",
        "case",
    },
    &.{
        "int",
        "float",
        "str",
        "bool",
        "bytes",
        "list",
        "dict",
        "set",
        "tuple",
        "object",
        "None",
        "self",
        "cls",
    },
    &.{ "True", "False", "None" },
);

const js_words = words(
    &.{
        "break",
        "case",
        "catch",
        "class",
        "const",
        "continue",
        "debugger",
        "default",
        "delete",
        "do",
        "else",
        "export",
        "extends",
        "finally",
        "for",
        "function",
        "if",
        "import",
        "in",
        "instanceof",
        "let",
        "new",
        "return",
        "super",
        "switch",
        "this",
        "throw",
        "try",
        "typeof",
        "var",
        "void",
        "while",
        "with",
        "yield",
        "async",
        "await",
        "static",
        "get",
        "set",
        "of",
        "from",
        "as",
        "interface",
        "type",
        "enum",
        "implements",
        "private",
        "public",
        "protected",
        "readonly",
        "namespace",
        "declare",
        "abstract",
    },
    &.{
        "string",
        "number",
        "boolean",
        "any",
        "unknown",
        "never",
        "void",
        "object",
        "bigint",
        "symbol",
    },
    &.{ "true", "false", "null", "undefined", "NaN", "Infinity" },
);

const json_words = words(&.{}, &.{}, &.{ "true", "false", "null" });

const bash_words = words(
    &.{
        "if",
        "then",
        "else",
        "elif",
        "fi",
        "for",
        "while",
        "until",
        "do",
        "done",
        "case",
        "esac",
        "in",
        "function",
        "select",
        "time",
        "coproc",
        "return",
        "exit",
        "export",
        "local",
        "readonly",
        "declare",
        "typeset",
        "unset",
        "shift",
        "source",
        "eval",
        "exec",
        "set",
        "cd",
        "echo",
        "printf",
        "test",
        "alias",
        "trap",
        "wait",
        "read",
        "true",
        "false",
        "break",
        "continue",
        "let",
        "printf",
    },
    &.{},
    &.{},
);

const yaml_words = words(&.{}, &.{}, &.{ "true", "false", "null", "yes", "no", "on", "off" });
const toml_words = words(&.{}, &.{}, &.{ "true", "false" });

const c_words = words(
    &.{
        "auto",
        "break",
        "case",
        "char",
        "const",
        "continue",
        "default",
        "do",
        "double",
        "else",
        "enum",
        "extern",
        "float",
        "for",
        "goto",
        "if",
        "inline",
        "int",
        "long",
        "register",
        "restrict",
        "return",
        "short",
        "signed",
        "sizeof",
        "static",
        "struct",
        "switch",
        "typedef",
        "union",
        "unsigned",
        "void",
        "volatile",
        "while",
        "_Bool",
        "NULL",
        "size_t",
        "ssize_t",
        "uint8_t",
        "uint16_t",
        "uint32_t",
        "uint64_t",
        "int8_t",
        "int16_t",
        "int32_t",
        "int64_t",
        "bool",
        "true",
        "false",
        "namespace",
        "template",
        "typename",
        "class",
        "public",
        "private",
        "protected",
        "virtual",
        "override",
        "new",
        "delete",
        "this",
        "using",
        "try",
        "catch",
        "throw",
        "constexpr",
        "operator",
        "friend",
        "nullptr",
        "static_cast",
        "dynamic_cast",
        "const_cast",
        "reinterpret_cast",
    },
    &.{},
    &.{},
);

const sql_words = words(
    &.{
        "select",
        "from",
        "where",
        "insert",
        "into",
        "values",
        "update",
        "set",
        "delete",
        "create",
        "table",
        "drop",
        "alter",
        "join",
        "left",
        "right",
        "inner",
        "outer",
        "on",
        "group",
        "by",
        "order",
        "having",
        "limit",
        "offset",
        "as",
        "and",
        "or",
        "not",
        "null",
        "is",
        "in",
        "like",
        "between",
        "union",
        "all",
        "distinct",
        "primary",
        "key",
        "foreign",
        "references",
        "index",
        "unique",
        "default",
        "check",
        "constraint",
        "case",
        "when",
        "then",
        "else",
        "end",
        "begin",
        "commit",
        "rollback",
        "with",
        "returning",
        "true",
        "false",
        "asc",
        "desc",
        "if",
        "exists",
        "rename",
        "truncate",
        "grant",
        "revoke",
        "explain",
        "analyze",
        "vacuum",
        "returning",
    },
    &.{
        "integer",
        "int",
        "bigint",
        "smallint",
        "text",
        "varchar",
        "char",
        "boolean",
        "timestamp",
        "timestamptz",
        "date",
        "numeric",
        "decimal",
        "json",
        "jsonb",
        "uuid",
        "bytea",
        "real",
        "double",
        "serial",
        "bigserial",
        "interval",
        "time",
    },
    &.{},
);

const nix_words = words(
    &.{
        "let",
        "in",
        "with",
        "rec",
        "inherit",
        "if",
        "then",
        "else",
        "assert",
        "or",
        "import",
    },
    &.{
        "string",
        "int",
        "float",
        "bool",
        "path",
        "list",
        "attrs",
        "null",
    },
    &.{ "true", "false", "null" },
);

const lua_words = words(
    &.{
        "and",
        "break",
        "do",
        "else",
        "elseif",
        "end",
        "false",
        "for",
        "function",
        "goto",
        "if",
        "in",
        "local",
        "nil",
        "not",
        "or",
        "repeat",
        "return",
        "then",
        "true",
        "until",
        "while",
    },
    &.{},
    &.{},
);

const java_words = words(
    &.{
        "abstract",
        "assert",
        "boolean",
        "break",
        "byte",
        "case",
        "catch",
        "char",
        "class",
        "const",
        "continue",
        "default",
        "do",
        "double",
        "else",
        "enum",
        "extends",
        "final",
        "finally",
        "float",
        "for",
        "goto",
        "if",
        "implements",
        "import",
        "instanceof",
        "int",
        "interface",
        "long",
        "native",
        "new",
        "package",
        "private",
        "protected",
        "public",
        "return",
        "short",
        "static",
        "strictfp",
        "super",
        "switch",
        "synchronized",
        "this",
        "throw",
        "throws",
        "transient",
        "try",
        "void",
        "volatile",
        "while",
        "var",
        "record",
        "sealed",
        "permits",
        "yield",
    },
    &.{
        "String",
        "Object",
        "Integer",
        "Long",
        "Boolean",
        "List",
        "Map",
        "Set",
    },
    &.{ "true", "false", "null" },
);

const ruby_words = words(
    &.{
        "alias",
        "and",
        "begin",
        "break",
        "case",
        "class",
        "def",
        "defined?",
        "do",
        "else",
        "elsif",
        "end",
        "ensure",
        "for",
        "if",
        "in",
        "module",
        "next",
        "not",
        "or",
        "redo",
        "rescue",
        "retry",
        "return",
        "self",
        "super",
        "then",
        "undef",
        "unless",
        "until",
        "when",
        "while",
        "yield",
        "require",
        "require_relative",
        "attr_reader",
        "attr_writer",
        "attr_accessor",
    },
    &.{ "String", "Integer", "Float", "Array", "Hash", "Symbol" },
    &.{ "true", "false", "nil" },
);

const docker_words = words(
    &.{
        "FROM",
        "RUN",
        "CMD",
        "LABEL",
        "EXPOSE",
        "ENV",
        "ADD",
        "COPY",
        "ENTRYPOINT",
        "VOLUME",
        "USER",
        "WORKDIR",
        "ARG",
        "ONBUILD",
        "STOPSIGNAL",
        "HEALTHCHECK",
        "SHELL",
        "AS",
    },
    &.{},
    &.{},
);

const BlockComment = struct {
    open: []const u8,
    close: []const u8,
    nested: bool = false,
};

const Spec = struct {
    line_comments: []const []const u8 = &.{},
    block_comments: []const BlockComment = &.{},
    words: Words = Words.initComptime(.{}),
    single_quotes: bool = true,
    backtick_strings: bool = false,
    triple_quotes: bool = false,
    key_values: bool = false,
    json_keys: bool = false,
    html: bool = false,
    bash_vars: bool = false,
    preprocessor: bool = false,
};

const c_block = [_]BlockComment{.{ .open = "/*", .close = "*/" }};
const nested_block = [_]BlockComment{.{ .open = "/*", .close = "*/", .nested = true }};
const sql_block = [_]BlockComment{.{ .open = "/*", .close = "*/" }};
const lua_block = [_]BlockComment{.{ .open = "--[[", .close = "]]" }};

fn specFor(lang: Language) Spec {
    return switch (lang) {
        .plain, .markdown, .diff, .html => .{ .html = true },
        .zig => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = zig_words,
        },
        .rust => .{
            .line_comments = &.{"//"},
            .block_comments = &nested_block,
            .words = rust_words,
        },
        .go => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = go_words,
            .backtick_strings = true,
        },
        .python => .{
            .line_comments = &.{"#"},
            .words = python_words,
            .triple_quotes = true,
        },
        .javascript, .typescript => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = js_words,
            .backtick_strings = true,
        },
        .json => .{
            .words = json_words,
            .single_quotes = false,
            .json_keys = true,
        },
        .bash => .{
            .line_comments = &.{"#"},
            .words = bash_words,
            .bash_vars = true,
        },
        .yaml => .{
            .line_comments = &.{"#"},
            .words = yaml_words,
            .key_values = true,
        },
        .toml => .{
            .line_comments = &.{"#"},
            .words = toml_words,
            .key_values = true,
        },
        .c => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = c_words,
            .preprocessor = true,
        },
        .cpp => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = c_words,
            .preprocessor = true,
        },
        .sql => .{
            .line_comments = &.{"--"},
            .block_comments = &sql_block,
            .words = sql_words,
            .single_quotes = true,
        },
        .css => .{
            .block_comments = &c_block,
            .key_values = true,
        },
        .nix => .{
            .line_comments = &.{"#"},
            .block_comments = &nested_block,
            .words = nix_words,
            .triple_quotes = true,
        },
        .lua => .{
            .line_comments = &.{"--"},
            .block_comments = &lua_block,
            .words = lua_words,
        },
        .java => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = java_words,
        },
        .ruby => .{
            .line_comments = &.{"#"},
            .words = ruby_words,
        },
        .dockerfile => .{
            .line_comments = &.{"#"},
            .words = docker_words,
        },
    };
}

fn addToken(
    tokens: *std.ArrayList(Token),
    allocator: Allocator,
    start: usize,
    end: usize,
    kind: Kind,
) Allocator.Error!void {
    try tokens.append(allocator, .{ .start = @intCast(start), .end = @intCast(end), .kind = kind });
}

pub fn tokenize(allocator: Allocator, text: []const u8, lang: Language) Allocator.Error![]Token {
    if (lang == .plain or lang == .markdown) return &.{};
    if (lang == .diff) return tokenizeDiff(allocator, text);
    if (lang == .html) return tokenizeHtml(allocator, text);
    const spec = specFor(lang);
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\n') {
            i += 1;
            continue;
        }
        if (spec.preprocessor and c == '#' and atLineStart(text, i)) {
            const end = mem.findScalarPos(u8, text, i, '\n') orelse text.len;
            try addToken(&tokens, allocator, i, end, .keyword);
            i = end;
            continue;
        }
        if (matchLineComment(text, i, spec.line_comments)) |end| {
            try addToken(&tokens, allocator, i, end, .comment);
            i = end;
            continue;
        }
        if (matchBlockComment(text, i, spec.block_comments)) |end| {
            try addToken(&tokens, allocator, i, end, .comment);
            i = end;
            continue;
        }
        if (spec.key_values and atLineStart(text, i)) {
            if (scanKey(text, i)) |key_end| {
                try addToken(&tokens, allocator, i, key_end, .attribute);
                i = key_end;
                continue;
            }
        }
        if (spec.bash_vars and c == '$' and i + 1 < text.len and isIdentStart(text[i + 1])) {
            var j = i + 1;
            while (j < text.len and isIdentContinue(text[j])) : (j += 1) {}
            try addToken(&tokens, allocator, i, j, .attribute);
            i = j;
            continue;
        }
        const quoted: bool = c == '"' or
            (c == '\'' and spec.single_quotes) or
            (c == '`' and spec.backtick_strings);
        if (quoted) {
            const end = scanString(text, i, c, spec.triple_quotes, spec.backtick_strings);
            const is_key = spec.json_keys and c == '"' and isFollowedByColon(text, end);
            const kind: Kind = if (is_key) .attribute else .string;
            try addToken(&tokens, allocator, i, end, kind);
            i = end;
            continue;
        }
        if (isDigit(c)) {
            const end = scanNumber(text, i);
            try addToken(&tokens, allocator, i, end, .number);
            i = end;
            continue;
        }
        if (isIdentStart(c)) {
            var end = i + 1;
            while (end < text.len and isIdentContinue(text[end])) : (end += 1) {}
            const word = text[i..end];
            if (spec.words.get(word)) |kind| {
                try addToken(&tokens, allocator, i, end, kind);
            } else if (end < text.len and text[end] == '(') {
                try addToken(&tokens, allocator, i, end, .function);
            } else if (isTypeName(word)) {
                try addToken(&tokens, allocator, i, end, .type_name);
            }
            i = end;
            continue;
        }
        i += 1;
    }
    return tokens.toOwnedSlice(allocator);
}

fn atLineStart(text: []const u8, index: usize) bool {
    var i = index;
    while (i > 0) {
        i -= 1;
        const c = text[i];
        if (c == '\n') return true;
        if (c != ' ' and c != '\t' and c != '-') return false;
    }
    return true;
}

fn scanKey(text: []const u8, start: usize) ?usize {
    var i = start;
    if (text[i] == '[') {
        const end = mem.findScalarPos(u8, text, i, ']') orelse return null;
        return end + 1;
    }
    if (text[i] == '-') {
        i += 1;
        while (i < text.len and text[i] == ' ') : (i += 1) {}
    }
    const key_start = i;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == ':' or c == '=') {
            if (i == key_start) return null;
            var end = i;
            while (end > key_start and text[end - 1] == ' ') end -= 1;
            return end;
        }
        switch (c) {
            '\n', '"', '\'', '#', '{', '}', ';' => return null,
            else => {},
        }
    }
    return null;
}

fn matchLineComment(text: []const u8, start: usize, prefixes: []const []const u8) ?usize {
    for (prefixes) |prefix| {
        if (mem.startsWith(u8, text[start..], prefix)) {
            return mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        }
    }
    return null;
}

fn matchBlockComment(text: []const u8, start: usize, blocks: []const BlockComment) ?usize {
    for (blocks) |block| {
        if (!mem.startsWith(u8, text[start..], block.open)) continue;
        var i = start + block.open.len;
        var depth: usize = 1;
        while (i < text.len) {
            if (block.nested and mem.startsWith(u8, text[i..], block.open)) {
                depth += 1;
                i += block.open.len;
            } else if (mem.startsWith(u8, text[i..], block.close)) {
                depth -= 1;
                i += block.close.len;
                if (depth == 0) return i;
            } else {
                i += 1;
            }
        }
        return text.len;
    }
    return null;
}

fn scanString(text: []const u8, start: usize, quote: u8, triple: bool, multiline: bool) usize {
    if (triple and start + 3 <= text.len and text[start] == quote and
        text[start + 1] == quote and text[start + 2] == quote)
    {
        const close = [3]u8{ quote, quote, quote };
        var i = start + 3;
        while (i + 3 <= text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                continue;
            }
            if (mem.eql(u8, text[i..][0..3], &close)) return i + 3;
        }
        return text.len;
    }
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (c == quote) return i + 1;
        if (c == '\n' and !multiline and quote != '`') return i;
    }
    return text.len;
}

fn isFollowedByColon(text: []const u8, index: usize) bool {
    var i = index;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    return i < text.len and text[i] == ':';
}

fn scanNumber(text: []const u8, start: usize) usize {
    var i = start;
    if (text[i] == '0' and i + 1 < text.len) {
        const next = text[i + 1];
        if (isRadixPrefix(next)) {
            i += 2;
            while (i < text.len and (ascii.isHex(text[i]) or text[i] == '_')) : (i += 1) {}
            return i;
        }
    }
    var seen_dot = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (isDigit(c) or c == '_') continue;
        if (c == '.' and !seen_dot and i + 1 < text.len and isDigit(text[i + 1])) {
            seen_dot = true;
            continue;
        }
        if ((c == 'e' or c == 'E') and i + 1 < text.len) {
            i += 1;
            if (text[i] == '+' or text[i] == '-') i += 1;
            continue;
        }
        if (c == 'u' or c == 'i' or c == 'f') {
            var j = i + 1;
            while (j < text.len and isDigit(text[j])) : (j += 1) {}
            if (j > i + 1) return j;
        }
        break;
    }
    return i;
}

fn isRadixPrefix(c: u8) bool {
    return switch (c) {
        'x', 'X', 'b', 'B', 'o', 'O' => true,
        else => false,
    };
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isIdentStart(c: u8) bool {
    return ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentContinue(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn isTypeName(word: []const u8) bool {
    if (word.len < 2) return false;
    if (!ascii.isUpper(word[0])) return false;
    for (word[1..]) |c| {
        if (ascii.isLower(c)) return true;
    }
    return false;
}

fn tokenizeDiff(allocator: Allocator, text: []const u8) Allocator.Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var line_start: usize = 0;
    while (line_start < text.len) {
        const newline = mem.findScalarPos(u8, text, line_start, '\n');
        const line_end = newline orelse text.len;
        const line = text[line_start..line_end];
        const kind: ?Kind = blk: {
            if (mem.startsWith(u8, line, "+++") or mem.startsWith(u8, line, "---") or
                mem.startsWith(u8, line, "diff ") or mem.startsWith(u8, line, "index "))
                break :blk .diff_meta;
            if (mem.startsWith(u8, line, "@@")) break :blk .diff_hunk;
            if (mem.startsWith(u8, line, "+")) break :blk .diff_add;
            if (mem.startsWith(u8, line, "-")) break :blk .diff_del;
            break :blk null;
        };
        if (kind) |k| {
            if (line_end > line_start) {
                try addToken(&tokens, allocator, line_start, line_end, k);
            }
        }
        line_start = if (newline != null) line_end + 1 else text.len;
    }
    return tokens.toOwnedSlice(allocator);
}

fn tokenizeHtml(allocator: Allocator, text: []const u8) Allocator.Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        if (mem.startsWith(u8, text[i..], "<!--")) {
            const close = mem.findPos(u8, text, i + 4, "-->") orelse text.len;
            const end = @min(close + 3, text.len);
            try addToken(&tokens, allocator, i, end, .comment);
            i = end;
            continue;
        }
        if (text[i] == '<') {
            const tag_start = i;
            i += 1;
            var name_start = i;
            if (i < text.len and text[i] == '/') i += 1;
            if (i < text.len and text[i] == '!') {
                var j = i;
                while (j < text.len and text[j] != '>') : (j += 1) {}
                const end = @min(j + 1, text.len);
                try addToken(&tokens, allocator, tag_start, end, .keyword);
                i = end;
                continue;
            }
            name_start = i;
            while (i < text.len) : (i += 1) {
                const c = text[i];
                if (!(ascii.isAlphanumeric(c) or c == '-' or c == ':')) break;
            }
            if (i > name_start) {
                try addToken(&tokens, allocator, name_start, i, .keyword);
            }
            while (i < text.len and text[i] != '>') {
                while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
                if (i >= text.len or text[i] == '>') break;
                if (text[i] == '"' or text[i] == '\'') {
                    const end = scanString(text, i, text[i], false, false);
                    try addToken(&tokens, allocator, i, end, .string);
                    i = end;
                    continue;
                }
                const attr_start = i;
                while (i < text.len) : (i += 1) {
                    const c = text[i];
                    if (c == '=' or c == '>' or ascii.isWhitespace(c)) break;
                }
                if (i > attr_start) {
                    try addToken(&tokens, allocator, attr_start, i, .attribute);
                }
                while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
                if (i < text.len and text[i] == '=') {
                    i += 1;
                    while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
                    if (i < text.len and (text[i] == '"' or text[i] == '\'')) {
                        const end = scanString(text, i, text[i], false, false);
                        try addToken(&tokens, allocator, i, end, .string);
                        i = end;
                    } else {
                        const value_start = i;
                        while (i < text.len) : (i += 1) {
                            const c = text[i];
                            if (c == '>' or ascii.isWhitespace(c)) break;
                        }
                        if (i > value_start) {
                            try addToken(&tokens, allocator, value_start, i, .string);
                        }
                    }
                }
            }
            if (i < text.len) i += 1;
            continue;
        }
        i += 1;
    }
    return tokens.toOwnedSlice(allocator);
}

test "language lookup handles aliases and unknown info strings" {
    try testing.expectEqual(Language.zig, Language.fromInfo("zig"));
    try testing.expectEqual(Language.typescript, Language.fromInfo("{.ts}"));
    try testing.expectEqual(Language.bash, Language.fromInfo("bash -e"));
    try testing.expectEqual(Language.plain, Language.fromInfo("not-a-language"));
    try testing.expectEqual(Language.plain, Language.fromInfo(null));
}

test "zig tokens separate keywords, types, strings, comments, and numbers" {
    const src =
        \\const std = @import("std");
        \\pub fn main() void {
        \\    var count: u32 = 42; // answer
        \\    const ok = true;
        \\}
    ;
    const toks = try tokenize(testing.allocator, src, .zig);
    defer testing.allocator.free(toks);
    var saw_keyword = false;
    var saw_type = false;
    var saw_string = false;
    var saw_number = false;
    var saw_comment = false;
    var saw_function = false;
    var saw_constant = false;
    for (toks) |t| {
        const text = src[t.start..t.end];
        switch (t.kind) {
            .keyword => if (mem.eql(u8, text, "const")) {
                saw_keyword = true;
            },
            .type_name => if (mem.eql(u8, text, "u32")) {
                saw_type = true;
            },
            .string => if (mem.eql(u8, text, "\"std\"")) {
                saw_string = true;
            },
            .number => if (mem.eql(u8, text, "42")) {
                saw_number = true;
            },
            .comment => if (mem.eql(u8, text, "// answer")) {
                saw_comment = true;
            },
            .function => if (mem.eql(u8, text, "main")) {
                saw_function = true;
            },
            .constant => if (mem.eql(u8, text, "true")) {
                saw_constant = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_keyword);
    try testing.expect(saw_type);
    try testing.expect(saw_string);
    try testing.expect(saw_number);
    try testing.expect(saw_comment);
    try testing.expect(saw_function);
    try testing.expect(saw_constant);
}

test "json distinguishes keys from values" {
    const src = "{\"name\": \"skink\", \"count\": 3, \"ok\": true}";
    const toks = try tokenize(testing.allocator, src, .json);
    defer testing.allocator.free(toks);
    var keys: usize = 0;
    for (toks) |t| {
        if (t.kind == .attribute) keys += 1;
    }
    try testing.expectEqual(@as(usize, 3), keys);
}

test "diff lines map to add, delete, hunk, and meta" {
    const src =
        \\diff --git a/x b/x
        \\@@ -1,2 +1,2 @@
        \\-old
        \\+new
        \\ same
    ;
    const toks = try tokenize(testing.allocator, src, .diff);
    defer testing.allocator.free(toks);
    try testing.expectEqual(@as(usize, 4), toks.len);
    try testing.expectEqual(Kind.diff_meta, toks[0].kind);
    try testing.expectEqual(Kind.diff_hunk, toks[1].kind);
    try testing.expectEqual(Kind.diff_del, toks[2].kind);
    try testing.expectEqual(Kind.diff_add, toks[3].kind);
}

test "html highlights tags, attributes, strings, and comments" {
    const src = "<a href=\"/x\" class=big>hi</a><!-- c -->";
    const toks = try tokenize(testing.allocator, src, .html);
    defer testing.allocator.free(toks);
    var tags: usize = 0;
    var attrs: usize = 0;
    var strings: usize = 0;
    var comments: usize = 0;
    for (toks) |t| switch (t.kind) {
        .keyword => tags += 1,
        .attribute => attrs += 1,
        .string => strings += 1,
        .comment => comments += 1,
        else => {},
    };
    try testing.expect(tags == 2 and attrs == 2 and strings == 2 and comments == 1);
}

test "yaml keys are attributes" {
    const src = "name: skink\ncount: 3\n";
    const toks = try tokenize(testing.allocator, src, .yaml);
    defer testing.allocator.free(toks);
    var keys: usize = 0;
    for (toks) |t| {
        if (t.kind == .attribute) keys += 1;
    }
    try testing.expectEqual(@as(usize, 2), keys);
}
