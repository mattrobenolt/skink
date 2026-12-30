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
    regex,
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
    jsonc,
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
            .{ "cjs", .javascript },
            .{ "ts", .typescript },
            .{ "typescript", .typescript },
            .{ "tsx", .typescript },
            .{ "mts", .typescript },
            .{ "cts", .typescript },
            .{ "json", .json },
            .{ "jsonc", .jsonc },
            .{ "json5", .jsonc },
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
            .{ "hpp", .cpp },
            .{ "hh", .cpp },
            .{ "c++", .cpp },
            .{ "sql", .sql },
            .{ "postgres", .sql },
            .{ "psql", .sql },
            .{ "mysql", .sql },
            .{ "sqlite", .sql },
            .{ "html", .html },
            .{ "htm", .html },
            .{ "xhtml", .html },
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
            .{ "containerfile", .dockerfile },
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
        "window",
        "partition",
        "over",
        "rows",
        "range",
        "groups",
        "filter",
        "within",
        "lateral",
        "cross",
        "full",
        "natural",
        "using",
        "conflict",
        "do",
        "nothing",
        "recursive",
        "materialized",
        "nulls",
        "first",
        "last",
        "fetch",
        "next",
        "only",
        "lock",
        "share",
        "nowait",
        "skip",
        "locked",
        "generated",
        "always",
        "identity",
        "stored",
        "function",
        "trigger",
        "view",
        "schema",
        "database",
        "sequence",
        "extension",
        "cast",
        "coalesce",
        "nullif",
        "cube",
        "rollup",
        "grouping",
        "sets",
        "preceding",
        "following",
        "unbounded",
        "current",
        "row",
        "excluded",
        "replace",
        "temp",
        "cascade",
        "add",
        "column",
        "to",
        "owner",
        "execute",
        "procedure",
        "returns",
        "return",
        "language",
        "declare",
        "cursor",
        "for",
        "merge",
        "matched",
        "collate",
        "ilike",
        "similar",
        "escape",
        "array",
        "any",
        "some",
    },
    &.{
        "integer",
        "int",
        "int2",
        "int4",
        "int8",
        "bigint",
        "smallint",
        "text",
        "varchar",
        "char",
        "boolean",
        "bool",
        "timestamp",
        "timestamptz",
        "date",
        "numeric",
        "decimal",
        "json",
        "jsonb",
        "jsonpath",
        "uuid",
        "bytea",
        "real",
        "float",
        "float4",
        "float8",
        "double",
        "serial",
        "bigserial",
        "interval",
        "time",
        "money",
        "inet",
        "cidr",
        "macaddr",
        "xml",
        "bit",
        "varbit",
        "tsvector",
        "tsquery",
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

const WordCase = enum { sensitive, lower, upper };
const CommentRule = enum { anywhere, word_start, line_start };
const AtSigil = enum { none, decorator, builtin, keyword };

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
    preprocessor: bool = false,
    word_case: WordCase = .sensitive,
    comment_rule: CommentRule = .anywhere,
    at_sigil: AtSigil = .none,
    zig_syntax: bool = false,
    rust_syntax: bool = false,
    js_syntax: bool = false,
    shell_syntax: bool = false,
    double_quote_ident: bool = false,
    css_syntax: bool = false,
};

const c_block = [_]BlockComment{.{ .open = "/*", .close = "*/" }};
const nested_block = [_]BlockComment{.{ .open = "/*", .close = "*/", .nested = true }};
const sql_block = [_]BlockComment{.{ .open = "/*", .close = "*/" }};
const lua_block = [_]BlockComment{.{ .open = "--[[", .close = "]]" }};

fn specFor(lang: Language) Spec {
    return switch (lang) {
        .plain, .markdown, .diff, .html => .{},
        .zig => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = zig_words,
            .at_sigil = .builtin,
            .zig_syntax = true,
        },
        .rust => .{
            .line_comments = &.{"//"},
            .block_comments = &nested_block,
            .words = rust_words,
            .rust_syntax = true,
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
            .at_sigil = .decorator,
        },
        .javascript, .typescript => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = js_words,
            .backtick_strings = true,
            .at_sigil = .decorator,
            .js_syntax = true,
        },
        .json => .{
            .words = json_words,
            .single_quotes = false,
            .json_keys = true,
        },
        .jsonc => .{
            .line_comments = &.{"//"},
            .block_comments = &c_block,
            .words = json_words,
            .single_quotes = false,
            .json_keys = true,
        },
        .bash => .{
            .line_comments = &.{"#"},
            .comment_rule = .word_start,
            .words = bash_words,
            .shell_syntax = true,
        },
        .yaml => .{
            .line_comments = &.{"#"},
            .comment_rule = .word_start,
            .words = yaml_words,
            .key_values = true,
        },
        .toml => .{
            .line_comments = &.{"#"},
            .words = toml_words,
            .key_values = true,
            .triple_quotes = true,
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
            .word_case = .lower,
            .double_quote_ident = true,
        },
        .css => .{
            .block_comments = &c_block,
            .key_values = true,
            .at_sigil = .keyword,
            .css_syntax = true,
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
            .at_sigil = .decorator,
        },
        .ruby => .{
            .line_comments = &.{"#"},
            .words = ruby_words,
            .at_sigil = .decorator,
        },
        .dockerfile => .{
            .line_comments = &.{"#"},
            .comment_rule = .line_start,
            .words = docker_words,
            .word_case = .upper,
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
    return tokenizeCode(allocator, text, specFor(lang));
}

fn tokenizeCode(allocator: Allocator, text: []const u8, spec: Spec) Allocator.Error![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            i += 1;
            continue;
        }
        i = (try scanCodeToken(allocator, &tokens, text, spec, i)) orelse i + 1;
    }
    return tokens.toOwnedSlice(allocator);
}

fn scanCodeToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    spec: Spec,
    start: usize,
) Allocator.Error!?usize {
    if (try scanPrefixToken(allocator, tokens, text, spec, start)) |end| return end;
    return scanAtomToken(allocator, tokens, text, spec, start);
}

fn scanPrefixToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    spec: Spec,
    start: usize,
) Allocator.Error!?usize {
    const c = text[start];
    if (spec.zig_syntax and c == '\\' and start + 1 < text.len and text[start + 1] == '\\') {
        const end = mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        try addToken(tokens, allocator, start, end, .string);
        return end;
    }
    if (spec.preprocessor and c == '#' and atLineStart(text, start)) {
        const end = try scanPreprocessor(allocator, tokens, text, start);
        return end;
    }
    if (matchLineComment(text, start, spec.line_comments, spec.comment_rule)) |end| {
        try addToken(tokens, allocator, start, end, .comment);
        return end;
    }
    if (matchBlockComment(text, start, spec.block_comments)) |end| {
        try addToken(tokens, allocator, start, end, .comment);
        return end;
    }
    if (spec.key_values and isKeyStartChar(c) and keyStartAllowed(text, start, spec)) {
        const key_end = if (spec.css_syntax) scanCssKey(text, start) else scanKey(text, start);
        if (key_end) |end| {
            try addToken(tokens, allocator, start, end, .attribute);
            return end;
        }
    }
    if (spec.shell_syntax) {
        if (c == '$') {
            const end = try scanShellVar(allocator, tokens, text, start);
            return end;
        }
        if (c == '-') {
            const end = try scanShellFlag(allocator, tokens, text, start);
            return end;
        }
    }
    if (spec.at_sigil != .none and c == '@') {
        const end = try scanAtToken(allocator, tokens, text, start, spec.at_sigil);
        return end;
    }
    if (spec.css_syntax and c == '#') {
        if (cssColorEnd(text, start)) |end| {
            try addToken(tokens, allocator, start, end, .number);
            return end;
        }
    }
    return null;
}

fn scanAtomToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    spec: Spec,
    start: usize,
) Allocator.Error!?usize {
    const c = text[start];
    if (spec.rust_syntax and isIdentStart(c)) {
        if (rustRawStringEnd(text, start)) |end| {
            try addToken(tokens, allocator, start, end, .string);
            return end;
        }
    }
    if (spec.js_syntax and c == '/') {
        if (jsRegexEnd(text, start)) |end| {
            try addToken(tokens, allocator, start, end, .regex);
            return end;
        }
    }
    if (try scanQuotedToken(allocator, tokens, text, spec, start)) |end| return end;
    if (isDigit(c)) {
        const end = scanNumber(text, start);
        try addToken(tokens, allocator, start, end, .number);
        return end;
    }
    if (isIdentStart(c) and !(spec.shell_syntax and c == '$')) {
        const end = try scanIdentifierToken(allocator, tokens, text, spec, start);
        return end;
    }
    return null;
}

fn scanQuotedToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    spec: Spec,
    start: usize,
) Allocator.Error!?usize {
    const c = text[start];
    if (spec.rust_syntax and c == '\'') {
        const end = try scanRustQuote(allocator, tokens, text, start);
        return end;
    }
    const quoted = c == '"' or
        (c == '\'' and spec.single_quotes) or
        (c == '`' and spec.backtick_strings);
    if (!quoted) return null;
    const end = scanString(text, start, c, spec.triple_quotes, spec.backtick_strings);
    const kind: Kind = if (spec.double_quote_ident and c == '"')
        .attribute
    else if (spec.json_keys and c == '"' and isFollowedByColon(text, end))
        .attribute
    else
        .string;
    try addToken(tokens, allocator, start, end, kind);
    return end;
}

fn scanIdentifierToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    spec: Spec,
    start: usize,
) Allocator.Error!usize {
    var end = start + 1;
    while (end < text.len and isIdentContinue(text[end])) : (end += 1) {}
    const word = text[start..end];
    if (lookupWord(spec, word)) |kind| {
        try addToken(tokens, allocator, start, end, kind);
    } else if (end < text.len and text[end] == '(') {
        try addToken(tokens, allocator, start, end, .function);
    } else if (isTypeName(word)) {
        try addToken(tokens, allocator, start, end, .type_name);
    }
    return end;
}

const max_word_lookup = 64;

fn lookupWord(spec: Spec, word: []const u8) ?Kind {
    var buf: [max_word_lookup]u8 = undefined;
    const key: []const u8 = switch (spec.word_case) {
        .sensitive => word,
        .lower => blk: {
            if (word.len > buf.len) return null;
            for (word, 0..) |c, i| buf[i] = ascii.toLower(c);
            break :blk buf[0..word.len];
        },
        .upper => blk: {
            if (word.len > buf.len) return null;
            for (word, 0..) |c, i| buf[i] = ascii.toUpper(c);
            break :blk buf[0..word.len];
        },
    };
    return spec.words.get(key);
}

fn scanPreprocessor(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
) Allocator.Error!usize {
    var i = start + 1;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    const name_start = i;
    while (i < text.len and ascii.isAlphabetic(text[i])) : (i += 1) {}
    if (i == name_start) return start + 1;
    try addToken(tokens, allocator, start, i, .keyword);
    const directive = text[name_start..i];
    if (mem.eql(u8, directive, "include") or
        mem.eql(u8, directive, "include_next") or
        mem.eql(u8, directive, "import"))
    {
        var j = i;
        while (j < text.len and (text[j] == ' ' or text[j] == '\t')) : (j += 1) {}
        if (j < text.len and text[j] == '<') {
            if (mem.findScalarPos(u8, text, j + 1, '>')) |close| {
                try addToken(tokens, allocator, j, close + 1, .string);
                return close + 1;
            }
        }
    }
    return i;
}

fn scanAtToken(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
    sigil: AtSigil,
) Allocator.Error!?usize {
    if (start + 1 >= text.len) return null;
    const first = text[start + 1];
    if (!(isIdentStart(first) or (sigil == .keyword and first == '-'))) return null;
    var end = start + 2;
    while (end < text.len and (isIdentContinue(text[end]) or
        (sigil == .keyword and text[end] == '-')))
    {
        end += 1;
    }
    const kind: Kind = switch (sigil) {
        .none => return null,
        .decorator => .attribute,
        .builtin => .function,
        .keyword => .keyword,
    };
    try addToken(tokens, allocator, start, end, kind);
    return end;
}

fn scanShellVar(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
) Allocator.Error!?usize {
    if (start + 1 >= text.len) return null;
    const next = text[start + 1];
    if (next == '{') {
        const close = mem.findScalarPos(u8, text, start + 2, '}') orelse return null;
        const end = close + 1;
        try addToken(tokens, allocator, start, end, .attribute);
        return end;
    }
    if (isIdentStart(next)) {
        var end = start + 2;
        while (end < text.len and isIdentContinue(text[end])) : (end += 1) {}
        try addToken(tokens, allocator, start, end, .attribute);
        return end;
    }
    if (isDigit(next) or isShellSpecialParam(next)) {
        try addToken(tokens, allocator, start, start + 2, .attribute);
        return start + 2;
    }
    return null;
}

fn isShellSpecialParam(c: u8) bool {
    return switch (c) {
        '?', '@', '*', '#', '$', '!', '-' => true,
        else => false,
    };
}

fn scanShellFlag(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
) Allocator.Error!?usize {
    if (start > 0 and isIdentContinue(text[start - 1])) return null;
    var i = start + 1;
    if (i < text.len and text[i] == '-') i += 1;
    if (i >= text.len or !ascii.isAlphabetic(text[i])) return null;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (ascii.isWhitespace(c) or isShellDelimiter(c)) break;
    }
    try addToken(tokens, allocator, start, i, .attribute);
    return i;
}

fn isShellDelimiter(c: u8) bool {
    return switch (c) {
        ';', '|', '&', '(', ')', '<', '>', '"', '\'', '`' => true,
        else => false,
    };
}

fn rustRawStringEnd(text: []const u8, start: usize) ?usize {
    var i = start;
    if (i < text.len and text[i] == 'b') i += 1;
    if (i >= text.len or text[i] != 'r') return null;
    i += 1;
    var hashes: usize = 0;
    while (i < text.len and text[i] == '#') : (i += 1) hashes += 1;
    if (i >= text.len or text[i] != '"') return null;
    i += 1;
    while (i < text.len) : (i += 1) {
        if (text[i] != '"') continue;
        var j = i + 1;
        var matched: usize = 0;
        while (matched < hashes and j < text.len and text[j] == '#') : (j += 1) matched += 1;
        if (matched == hashes) return j;
    }
    return text.len;
}

fn scanRustQuote(
    allocator: Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
) Allocator.Error!usize {
    if (rustCharEnd(text, start)) |end| {
        try addToken(tokens, allocator, start, end, .string);
        return end;
    }
    if (start + 1 < text.len and isIdentStart(text[start + 1])) {
        var end = start + 2;
        while (end < text.len and isIdentContinue(text[end])) : (end += 1) {}
        try addToken(tokens, allocator, start, end, .attribute);
        return end;
    }
    return start + 1;
}

fn rustCharEnd(text: []const u8, start: usize) ?usize {
    var i = start + 1;
    if (i >= text.len) return null;
    if (text[i] == '\\') {
        i += 1;
        if (i >= text.len) return null;
        if (text[i] == 'u' and i + 1 < text.len and text[i + 1] == '{') {
            i += 2;
            while (i < text.len and text[i] != '}') : (i += 1) {}
            if (i < text.len) i += 1;
        } else if (text[i] == 'x' and i + 2 < text.len) {
            i += 3;
        } else {
            i += 1;
        }
    } else {
        const lead = text[i];
        const width: usize = switch (lead) {
            0x00...0x7F => 1,
            0xC0...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF7 => 4,
            else => 1,
        };
        i += @min(width, text.len - i);
    }
    if (i < text.len and text[i] == '\'') return i + 1;
    return null;
}

const js_regex_prefix_words = StaticStringMap(bool).initComptime(.{
    .{ "return", true },
    .{ "throw", true },
    .{ "case", true },
    .{ "delete", true },
    .{ "void", true },
    .{ "typeof", true },
    .{ "instanceof", true },
    .{ "in", true },
    .{ "of", true },
    .{ "new", true },
    .{ "yield", true },
    .{ "await", true },
    .{ "else", true },
    .{ "do", true },
});

fn jsRegexEnd(text: []const u8, start: usize) ?usize {
    if (!jsRegexAllowed(text, start)) return null;
    var i = start + 1;
    var in_class = false;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\\') {
            i += 1;
            if (i >= text.len) return null;
            continue;
        }
        if (c == '\n' or c == '\r') return null;
        if (c == '[') {
            in_class = true;
            continue;
        }
        if (c == ']') {
            in_class = false;
            continue;
        }
        if (c == '/' and !in_class) {
            var end = i + 1;
            while (end < text.len and ascii.isAlphabetic(text[end])) : (end += 1) {}
            return end;
        }
    }
    return null;
}

// A regex literal can start after punctuation or a keyword, never after a
// value such as an identifier or a closing bracket.
fn jsRegexAllowed(text: []const u8, start: usize) bool {
    var i = start;
    while (i > 0) {
        i -= 1;
        const c = text[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        if (isRegexPrefix(c)) {
            if ((c == '+' or c == '-') and i > 0 and text[i - 1] == c) return false;
            return true;
        }
        if (isIdentContinue(c)) {
            var begin = i;
            while (begin > 0 and isIdentContinue(text[begin - 1])) begin -= 1;
            return js_regex_prefix_words.get(text[begin .. i + 1]) != null;
        }
        return false;
    }
    return true;
}

fn isRegexPrefix(c: u8) bool {
    return mem.findScalar(u8, "([{,;:=!?&|^~+-*%<>", c) != null;
}

fn cssColorEnd(text: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < text.len and ascii.isHex(text[i])) : (i += 1) {}
    const digits = i - start - 1;
    if (digits != 3 and digits != 4 and digits != 6 and digits != 8) return null;
    if (i < text.len and
        (ascii.isAlphanumeric(text[i]) or text[i] == '_' or text[i] == '-')) return null;
    return i;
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

fn isKeyStartChar(c: u8) bool {
    return isIdentStart(c) or c == '-' or c == '[';
}

// CSS property names follow `{` or `;`; line starts also include selectors.
fn keyStartAllowed(text: []const u8, start: usize, spec: Spec) bool {
    if (!spec.css_syntax) return atLineStart(text, start);
    var i = start;
    while (i > 0) {
        const c = text[i - 1];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            i -= 1;
            continue;
        }
        return c == '{' or c == ';';
    }
    return false;
}

fn scanCssKey(text: []const u8, start: usize) ?usize {
    var i = start;
    if (text[i] == '-') i += 1;
    if (i >= text.len) return null;
    if (!(ascii.isAlphabetic(text[i]) or text[i] == '_' or text[i] == '-')) return null;
    while (i < text.len and
        (ascii.isAlphanumeric(text[i]) or text[i] == '-' or text[i] == '_')) : (i += 1)
    {}
    if (i < text.len and text[i] == ':') return i;
    return null;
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

fn matchLineComment(
    text: []const u8,
    start: usize,
    prefixes: []const []const u8,
    rule: CommentRule,
) ?usize {
    for (prefixes) |prefix| {
        if (!mem.startsWith(u8, text[start..], prefix)) continue;
        if (!lineCommentAllowed(text, start, rule)) continue;
        return mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    }
    return null;
}

fn lineCommentAllowed(text: []const u8, start: usize, rule: CommentRule) bool {
    return switch (rule) {
        .anywhere => true,
        .word_start => start == 0 or isCommentBoundary(text[start - 1]),
        .line_start => blk: {
            var i = start;
            while (i > 0 and (text[i - 1] == ' ' or text[i - 1] == '\t')) : (i -= 1) {}
            break :blk i == 0 or text[i - 1] == '\n';
        },
    };
}

fn isCommentBoundary(c: u8) bool {
    return ascii.isWhitespace(c) or switch (c) {
        ';', '|', '&', '(', ')', '<', '>' => true,
        else => false,
    };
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
    if (i + 1 < text.len and text[i] == '0' and isRadixPrefix(text[i + 1])) {
        const prefix = text[i + 1];
        i += 2;
        while (i < text.len and (isRadixDigit(prefix, text[i]) or text[i] == '_')) : (i += 1) {}
        return scanNumberSuffix(text, i);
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
            const next = text[i + 1];
            const signed = (next == '+' or next == '-') and
                i + 2 < text.len and isDigit(text[i + 2]);
            if (!isDigit(next) and !signed) break;
            i += 1;
            if (text[i] == '+' or text[i] == '-') i += 1;
            continue;
        }
        if (isNumberSuffixStart(c)) return scanNumberSuffix(text, i);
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

fn isRadixDigit(prefix: u8, c: u8) bool {
    return switch (ascii.toLower(prefix)) {
        'x' => ascii.isHex(c),
        'b' => c == '0' or c == '1',
        'o' => c >= '0' and c <= '7',
        else => false,
    };
}

fn isNumberSuffixStart(c: u8) bool {
    return switch (c) {
        'u', 'U', 'i', 'I', 'f', 'F', 'l', 'L', 'j', 'J' => true,
        else => false,
    };
}

fn scanNumberSuffix(text: []const u8, start: usize) usize {
    if (start >= text.len or !isNumberSuffixStart(text[start])) return start;
    var i = start + 1;
    while (i < text.len and (ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
    return i;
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

const HtmlTag = struct {
    end: usize,
    embedded: ?Language = null,
    self_closing: bool = false,
};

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
            const tag = try scanHtmlTag(allocator, text, i, &tokens);
            i = tag.end;
            if (tag.embedded) |lang| {
                const close = findHtmlClose(text, i, lang);
                if (close > i) try tokenizeHtmlEmbedded(allocator, text, i, close, lang, &tokens);
                i = close;
            }
            continue;
        }
        i += 1;
    }
    return tokens.toOwnedSlice(allocator);
}

fn scanHtmlTag(
    allocator: Allocator,
    text: []const u8,
    start: usize,
    tokens: *std.ArrayList(Token),
) Allocator.Error!HtmlTag {
    var i = start + 1;
    const is_closing = i < text.len and text[i] == '/';
    if (is_closing) i += 1;
    if (i < text.len and text[i] == '!') {
        while (i < text.len and text[i] != '>') : (i += 1) {}
        const end = @min(i + 1, text.len);
        try addToken(tokens, allocator, start, end, .keyword);
        return .{ .end = end };
    }
    const name_start = i;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (!(ascii.isAlphanumeric(c) or c == '-' or c == ':')) break;
    }
    const tag_name = text[name_start..i];
    if (i > name_start) try addToken(tokens, allocator, name_start, i, .keyword);
    const self_closing = try scanHtmlAttrs(allocator, text, &i, tokens);
    if (i < text.len and text[i] == '>') i += 1;
    const embedded: ?Language = if (is_closing or self_closing)
        null
    else if (ascii.eqlIgnoreCase(tag_name, "script"))
        .javascript
    else if (ascii.eqlIgnoreCase(tag_name, "style"))
        .css
    else
        null;
    return .{ .end = i, .embedded = embedded, .self_closing = self_closing };
}

fn scanHtmlAttrs(
    allocator: Allocator,
    text: []const u8,
    index: *usize,
    tokens: *std.ArrayList(Token),
) Allocator.Error!bool {
    var i = index.*;
    var self_closing = false;
    while (i < text.len and text[i] != '>') {
        while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
        if (i >= text.len or text[i] == '>') break;
        if (text[i] == '/' and i + 1 < text.len and text[i + 1] == '>') {
            self_closing = true;
            i += 1;
            break;
        }
        if (text[i] == '"' or text[i] == '\'') {
            const end = scanString(text, i, text[i], false, false);
            try addToken(tokens, allocator, i, end, .string);
            i = end;
            continue;
        }
        const attr_start = i;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '=' or c == '>' or ascii.isWhitespace(c)) break;
        }
        if (i > attr_start) try addToken(tokens, allocator, attr_start, i, .attribute);
        while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
        if (i < text.len and text[i] == '=') {
            i += 1;
            while (i < text.len and ascii.isWhitespace(text[i])) : (i += 1) {}
            if (i < text.len and (text[i] == '"' or text[i] == '\'')) {
                const end = scanString(text, i, text[i], false, false);
                try addToken(tokens, allocator, i, end, .string);
                i = end;
            } else {
                const value_start = i;
                while (i < text.len and text[i] != '>' and
                    !ascii.isWhitespace(text[i])) : (i += 1)
                {}
                if (i > value_start) try addToken(tokens, allocator, value_start, i, .string);
            }
        }
    }
    index.* = i;
    return self_closing;
}

fn tokenizeHtmlEmbedded(
    allocator: Allocator,
    text: []const u8,
    start: usize,
    end: usize,
    lang: Language,
    tokens: *std.ArrayList(Token),
) Allocator.Error!void {
    const sub = try tokenize(allocator, text[start..end], lang);
    defer if (sub.len > 0) allocator.free(sub);
    for (sub) |tok| {
        const tok_start = start + @as(usize, @intCast(tok.start));
        const tok_end = start + @as(usize, @intCast(tok.end));
        try addToken(tokens, allocator, tok_start, tok_end, tok.kind);
    }
}

fn findHtmlClose(text: []const u8, start: usize, lang: Language) usize {
    const needle = switch (lang) {
        .javascript => "</script",
        .css => "</style",
        else => return text.len,
    };
    var i = start;
    while (i + needle.len <= text.len) : (i += 1) {
        if (text[i] != '<') continue;
        if (!ascii.eqlIgnoreCase(text[i..][0..needle.len], needle)) continue;
        const after = i + needle.len;
        if (after >= text.len or text[after] == '>' or ascii.isWhitespace(text[after])) return i;
    }
    return text.len;
}

fn tokenFor(src: []const u8, toks: []const Token, text: []const u8) ?Token {
    for (toks) |tok| {
        if (mem.eql(u8, src[tok.start..tok.end], text)) return tok;
    }
    return null;
}

fn expectTokenKind(src: []const u8, toks: []const Token, text: []const u8, kind: Kind) !void {
    const tok = tokenFor(src, toks, text) orelse return error.MissingToken;
    try testing.expectEqual(kind, tok.kind);
}

fn expectNoToken(src: []const u8, toks: []const Token, text: []const u8) !void {
    if (tokenFor(src, toks, text) != null) return error.UnexpectedToken;
}

fn countKind(toks: []const Token, kind: Kind) usize {
    var count: usize = 0;
    for (toks) |tok| {
        if (tok.kind == kind) count += 1;
    }
    return count;
}

test "language lookup handles aliases and unknown info strings" {
    try testing.expectEqual(Language.zig, Language.fromInfo("zig"));
    try testing.expectEqual(Language.typescript, Language.fromInfo("{.ts}"));
    try testing.expectEqual(Language.jsonc, Language.fromInfo("jsonc"));
    try testing.expectEqual(Language.dockerfile, Language.fromInfo("containerfile"));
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

test "sql keywords are case-insensitive and quoted identifiers are attributes" {
    const src = "SELECT \"user\" FROM users WHERE id = 1;";
    const toks = try tokenize(testing.allocator, src, .sql);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "SELECT", .keyword);
    try expectTokenKind(src, toks, "\"user\"", .attribute);
    try expectTokenKind(src, toks, "FROM", .keyword);
    try expectNoToken(src, toks, "users");
}

test "bash variables, flags, and comments follow shell rules" {
    const src =
        \\# note
        \\echo $(date) $HOME ${PATH} $? foo#bar
        \\zig build --release -Doptimize=fast
    ;
    const toks = try tokenize(testing.allocator, src, .bash);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "# note", .comment);
    try expectTokenKind(src, toks, "$HOME", .attribute);
    try expectTokenKind(src, toks, "${PATH}", .attribute);
    try expectTokenKind(src, toks, "$?", .attribute);
    try testing.expectEqual(@as(usize, 0), countKind(toks, .function));
    try expectNoToken(src, toks, "#bar");
    try expectTokenKind(src, toks, "--release", .attribute);
    try expectTokenKind(src, toks, "-Doptimize=fast", .attribute);
}

test "zig recognizes builtins and multiline strings" {
    const src = "const s =\n    \\\\hello\n    = @import(\"std\");";
    const toks = try tokenize(testing.allocator, src, .zig);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "\\\\hello", .string);
    try expectTokenKind(src, toks, "@import", .function);
}

test "rust keeps lifetimes, chars, and raw strings separate" {
    const src = "fn f<'a>(x: &'a str) -> char { let r = r#\"say \"hi\"\"#; 'x' }";
    const toks = try tokenize(testing.allocator, src, .rust);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "'a", .attribute);
    try expectTokenKind(src, toks, "'x'", .string);
    try expectTokenKind(src, toks, "r#\"say \"hi\"\"#", .string);
    try expectTokenKind(src, toks, "fn", .keyword);
}

test "javascript regex literals do not swallow following code" {
    const src = "const re = /a\\/b\"c/g; const x = a / b;";
    const toks = try tokenize(testing.allocator, src, .javascript);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "/a\\/b\"c/g", .regex);
    try testing.expectEqual(@as(usize, 1), countKind(toks, .regex));
    try testing.expectEqual(@as(usize, 0), countKind(toks, .string));
    try expectTokenKind(src, toks, "const", .keyword);
}

test "decorators and jsonc comments are recognized" {
    const py = "@app.route\ndef greet():\n    pass";
    const py_toks = try tokenize(testing.allocator, py, .python);
    defer testing.allocator.free(py_toks);
    try expectTokenKind(py, py_toks, "@app", .attribute);
    try expectTokenKind(py, py_toks, "def", .keyword);
    const js = "{\"a\": 1 // note\n}";
    const js_toks = try tokenize(testing.allocator, js, .jsonc);
    defer testing.allocator.free(js_toks);
    try expectTokenKind(js, js_toks, "\"a\"", .attribute);
    try expectTokenKind(js, js_toks, "// note", .comment);
}

test "html embeds javascript and css highlighting" {
    const src = "<style>.a { color: #fff; }</style><script>const r = /x/;</script>";
    const toks = try tokenize(testing.allocator, src, .html);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "color", .attribute);
    try expectTokenKind(src, toks, "#fff", .number);
    try expectTokenKind(src, toks, "const", .keyword);
    try expectTokenKind(src, toks, "/x/", .regex);
}

test "css highlights at-rules, properties, and colors" {
    const src = "@media (min-width: 1px) { .a { color: #ff00aa; } }";
    const toks = try tokenize(testing.allocator, src, .css);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "@media", .keyword);
    try expectTokenKind(src, toks, "color", .attribute);
    try expectTokenKind(src, toks, "#ff00aa", .number);
}

test "toml multiline strings and yaml comment boundaries" {
    const toml = "key = \"\"\"line one\nline two\"\"\"";
    const toml_toks = try tokenize(testing.allocator, toml, .toml);
    defer testing.allocator.free(toml_toks);
    try expectTokenKind(toml, toml_toks, "\"\"\"line one\nline two\"\"\"", .string);
    const yaml = "url: http://example.com#frag\n# note\n";
    const yaml_toks = try tokenize(testing.allocator, yaml, .yaml);
    defer testing.allocator.free(yaml_toks);
    try expectNoToken(yaml, yaml_toks, "#frag");
    try expectTokenKind(yaml, yaml_toks, "# note", .comment);
}

test "numbers stop at invalid radix digits and keep type suffixes" {
    const src = "0b102 0xff_u8 42usize 3.14f32 1e-3";
    const toks = try tokenize(testing.allocator, src, .zig);
    defer testing.allocator.free(toks);
    try expectTokenKind(src, toks, "0b10", .number);
    try expectTokenKind(src, toks, "0xff_u8", .number);
    try expectTokenKind(src, toks, "42usize", .number);
    try expectTokenKind(src, toks, "3.14f32", .number);
    try expectTokenKind(src, toks, "1e-3", .number);
}

test "dockerfile and c preprocessor keywords are recognized" {
    const docker = "from alpine\nRUN echo hi # not comment\n# note";
    const docker_toks = try tokenize(testing.allocator, docker, .dockerfile);
    defer testing.allocator.free(docker_toks);
    try expectTokenKind(docker, docker_toks, "from", .keyword);
    try expectTokenKind(docker, docker_toks, "RUN", .keyword);
    try expectNoToken(docker, docker_toks, "# not comment");
    try expectTokenKind(docker, docker_toks, "# note", .comment);
    const c = "#include <stdio.h>\nint main(void) { return 0; }";
    const c_toks = try tokenize(testing.allocator, c, .c);
    defer testing.allocator.free(c_toks);
    try expectTokenKind(c, c_toks, "#include", .keyword);
    try expectTokenKind(c, c_toks, "<stdio.h>", .string);
    try expectTokenKind(c, c_toks, "int", .keyword);
}
