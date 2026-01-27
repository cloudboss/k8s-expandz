//! A library to expand variables in the style of Kubernetes pod manifests.
//!
//! This library provides functions to expand environment variable references
//! using the `$(VAR_NAME)` syntax, similar to how Kubernetes handles variable
//! expansion in pod specifications.
//!
//! ## Example
//! ```zig
//! const std = @import("std");
//! const k8s_expand = @import("k8s_expand");
//!
//! var env = std.StringHashMap([]const u8).init(allocator);
//! try env.put("FOO", "bar");
//! try env.put("BAZ", "qux");
//!
//! const maps = [_]*const std.StringHashMap([]const u8){&env};
//! const result = try k8s_expand.expand(allocator, "Hello $(FOO)!", &maps);
//! // result == "Hello bar!"
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const OPERATOR: u8 = '$';
const REFERENCE_OPENER: u8 = '(';
const REFERENCE_CLOSER: u8 = ')';

/// Wraps a variable name in the expansion syntax: `$(name)`
pub fn syntaxWrap(allocator: Allocator, input: []const u8) ![]u8 {
    var result = try allocator.alloc(u8, input.len + 3);
    result[0] = OPERATOR;
    result[1] = REFERENCE_OPENER;
    @memcpy(result[2 .. 2 + input.len], input);
    result[result.len - 1] = REFERENCE_CLOSER;
    return result;
}

/// Result of attempting to read a variable name from the input.
const ReadResult = struct {
    /// The text to output (either the resolved value or literal text).
    text: []const u8,
    /// Whether this was a valid variable reference.
    is_var: bool,
    /// How many bytes to advance past in the input (not counting the initial $).
    advance: usize,
    /// Whether text was allocated and needs to be freed.
    allocated: bool,
};

/// Attempts to read a variable name from input that starts after a '$'.
/// Returns the parsed result including whether it's a variable reference.
fn tryReadVariableName(allocator: Allocator, input: []const u8) !ReadResult {
    if (input.len == 0) {
        return ReadResult{
            .text = "$",
            .is_var = false,
            .advance = 0,
            .allocated = false,
        };
    }

    const next = input[0];
    switch (next) {
        OPERATOR => {
            // $$ -> escaped $
            return ReadResult{
                .text = "$",
                .is_var = false,
                .advance = 1,
                .allocated = false,
            };
        },
        REFERENCE_OPENER => {
            // Look for closing )
            for (input[1..], 1..) |c, i| {
                if (c == REFERENCE_CLOSER) {
                    // Found $(VAR_NAME)
                    return ReadResult{
                        .text = input[1..i],
                        .is_var = true,
                        .advance = i + 1,
                        .allocated = false,
                    };
                }
            }
            // Unterminated $(
            const text = try allocator.alloc(u8, 2);
            text[0] = OPERATOR;
            text[1] = REFERENCE_OPENER;
            return ReadResult{
                .text = text,
                .is_var = false,
                .advance = 1,
                .allocated = true,
            };
        },
        else => {
            // $X where X is not ( or $ -> pass through literally
            const text = try allocator.alloc(u8, 2);
            text[0] = OPERATOR;
            text[1] = next;
            return ReadResult{
                .text = text,
                .is_var = false,
                .advance = 1,
                .allocated = true,
            };
        },
    }
}

/// Context type for variable lookups - an array of string hash maps.
pub const Context = []const *const std.StringHashMap([]const u8);

/// Looks up a variable name in the given context maps.
/// Returns the value if found, or null if not found in any map.
pub fn lookup(context: Context, name: []const u8) ?[]const u8 {
    for (context) |map| {
        if (map.get(name)) |value| {
            return value;
        }
    }
    return null;
}

/// Expands all `$(VAR_NAME)` references in the input string.
///
/// Variables are looked up in the context maps in order. If a variable
/// is not found, the reference is preserved literally in the output.
///
/// Escape sequences:
/// - `$$` becomes a literal `$`
/// - `$(VAR)` where VAR is undefined becomes `$(VAR)` (preserved)
/// - `${VAR}` is not expanded (shell syntax, passed through)
///
/// The returned string is allocated with the provided allocator and
/// must be freed by the caller.
pub fn expand(allocator: Allocator, input: []const u8, context: Context) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    var cursor: usize = 0;

    while (cursor < input.len) {
        if (input[cursor] == OPERATOR and cursor + 1 < input.len) {
            const read_result = try tryReadVariableName(allocator, input[cursor + 1 ..]);
            defer if (read_result.allocated) allocator.free(@constCast(read_result.text));

            if (read_result.is_var) {
                // Look up the variable
                if (lookup(context, read_result.text)) |value| {
                    try buf.appendSlice(allocator, value);
                } else {
                    // Variable not found, preserve the original syntax
                    const wrapped = try syntaxWrap(allocator, read_result.text);
                    defer allocator.free(wrapped);
                    try buf.appendSlice(allocator, wrapped);
                }
            } else {
                // Not a variable reference, append the literal text
                try buf.appendSlice(allocator, read_result.text);
            }

            cursor += 1 + read_result.advance;
        } else if (input[cursor] == OPERATOR and cursor + 1 == input.len) {
            // Trailing $ at end of string
            try buf.append(allocator, OPERATOR);
            cursor += 1;
        } else {
            try buf.append(allocator, input[cursor]);
            cursor += 1;
        }
    }

    return try buf.toOwnedSlice(allocator);
}

/// Expands variables in a string, returning a slice that may or may not be allocated.
/// If no expansion was needed, returns the original input (not allocated).
/// If expansion occurred, returns an allocated copy.
/// Caller must check if result.ptr != input.ptr to know if freeing is needed.
pub fn expandMaybeAlloc(allocator: Allocator, input: []const u8, context: Context) ![]const u8 {
    // Quick check: if no $ in input, return as-is
    if (std.mem.indexOfScalar(u8, input, OPERATOR) == null) {
        return input;
    }

    return expand(allocator, input, context);
}

// ============================================================================
// Tests
// ============================================================================

test "syntaxWrap" {
    const result = try syntaxWrap(testing.allocator, "FOO");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(FOO)", result);
}

test "tryReadVariableName escaped dollar" {
    const result = try tryReadVariableName(testing.allocator, "$FOO");
    try testing.expectEqualStrings("$", result.text);
    try testing.expect(!result.is_var);
    try testing.expectEqual(@as(usize, 1), result.advance);
}

test "tryReadVariableName variable reference" {
    const result = try tryReadVariableName(testing.allocator, "(VAR_A)");
    try testing.expectEqualStrings("VAR_A", result.text);
    try testing.expect(result.is_var);
    try testing.expectEqual(@as(usize, 7), result.advance);
}

test "tryReadVariableName unterminated" {
    const result = try tryReadVariableName(testing.allocator, "(VAR_A");
    defer if (result.allocated) testing.allocator.free(@constCast(result.text));
    try testing.expectEqualStrings("$(", result.text);
    try testing.expect(!result.is_var);
    try testing.expectEqual(@as(usize, 1), result.advance);
}

test "tryReadVariableName bare variable" {
    const result = try tryReadVariableName(testing.allocator, "VAR_A");
    defer if (result.allocated) testing.allocator.free(@constCast(result.text));
    try testing.expectEqualStrings("$V", result.text);
    try testing.expect(!result.is_var);
    try testing.expectEqual(@as(usize, 1), result.advance);
}

test "expand whole string" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("A", result);
}

test "expand repeat" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A)-$(VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("A-A", result);
}

test "expand beginning" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A)-1", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("A-1", result);
}

test "expand middle" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "___$(VAR_B)___", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("___B___", result);
}

test "expand end" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_C", "C");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "___$(VAR_C)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("___C", result);
}

test "expand compound" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_B", "B");
    try env.put("VAR_C", "C");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A)_$(VAR_B)_$(VAR_C)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("A_B_C", result);
}

test "expand escape and expand" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$(VAR_B)_$(VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_B)_A", result);
}

test "expand compound escape" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$(VAR_A)_$$(VAR_B)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_A)_$(VAR_B)", result);
}

test "expand mixed in escapes" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "f000-$$VAR_A", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("f000-$VAR_A", result);
}

test "expand backslash escape ignored" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_C", "C");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo\\$(VAR_C)bar", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo\\Cbar", result);
}

test "expand backslash escape ignored double" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_C", "C");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo\\\\$(VAR_C)bar", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo\\\\Cbar", result);
}

test "expand lots of backslashes" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo\\\\\\\\$(VAR_A)bar", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo\\\\\\\\Abar", result);
}

test "expand nested var references" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A$(VAR_B))", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_A$(VAR_B))", result);
}

test "expand nested var references second type" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A$(VAR_B)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_A$(VAR_B)", result);
}

test "expand value is a reference" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_REF", "$(VAR_A)");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_REF)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_A)", result);
}

test "expand value is a reference x 2" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");
    try env.put("VAR_REF", "$(VAR_A)");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "%%$(VAR_REF)--$(VAR_REF)%%", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("%%$(VAR_A)--$(VAR_A)%%", result);
}

test "expand empty var" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_EMPTY", "");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo$(VAR_EMPTY)bar", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foobar", result);
}

test "expand unterminated expression" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo$(VAR_Awhoops!", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo$(VAR_Awhoops!", result);
}

test "expand expression without operator" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "f00__(VAR_A)__", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("f00__(VAR_A)__", result);
}

test "expand shell special vars pass through" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$?_boo_$!", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$?_boo_$!", result);
}

test "expand bare operators are ignored" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$VAR_A", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$VAR_A", result);
}

test "expand undefined vars are passed through" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_DNE)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(VAR_DNE)", result);
}

test "expand multiple even operators var undefined" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$$$$$(BIG_MONEY)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$$$(BIG_MONEY)", result);
}

test "expand multiple even operators var defined" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$$$$$(VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$$$(VAR_A)", result);
}

test "expand multiple odd operators var undefined" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$$$$$$(GOOD_ODDS)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$$$$(GOOD_ODDS)", result);
}

test "expand multiple odd operators var defined" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$$$$$$$(VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$$$A", result);
}

test "expand missing open expression" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$VAR_A)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$VAR_A)", result);
}

test "expand shell syntax ignored" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "${VAR_A}", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("${VAR_A}", result);
}

test "expand trailing incomplete expression not consumed" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_B", "B");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_B)_______$(A", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("B_______$(A", result);
}

test "expand trailing incomplete expression no content not consumed" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_C", "C");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_C)_______$(", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("C_______$(", result);
}

test "expand operator at end of input string is preserved" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(VAR_A)foobarzab$", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("Afoobarzab$", result);
}

test "expand shell escaped incomplete expr" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo-\\$(VAR_A", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo-\\$(VAR_A", result);
}

test "expand lots of $( in middle" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "--$($($($($--", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("--$($($($($--", result);
}

test "expand lots of $( in beginning" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$($($($($--foo$(", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$($($($($--foo$(", result);
}

test "expand lots of $( at end" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "foo0--$($($($(" , &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("foo0--$($($($(", result);
}

test "expand escaped operators in variable names are not escaped" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "$(foo$$var)", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("$(foo$$var)", result);
}

test "expand newline not expanded" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const result = try expand(testing.allocator, "\n", &maps);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("\n", result);
}

test "expand dual context" {
    var env1 = std.StringHashMap([]const u8).init(testing.allocator);
    defer env1.deinit();
    try env1.put("VAR_A", "A");
    try env1.put("VAR_EMPTY", "");

    var env2 = std.StringHashMap([]const u8).init(testing.allocator);
    defer env2.deinit();
    try env2.put("VAR_B", "B");
    try env2.put("VAR_C", "C");
    try env2.put("VAR_REF", "$(VAR_A)");

    const maps = [_]*const std.StringHashMap([]const u8){ &env1, &env2 };

    // Test that variables from both contexts are accessible
    const result1 = try expand(testing.allocator, "$(VAR_A)_$(VAR_B)_$(VAR_C)", &maps);
    defer testing.allocator.free(result1);
    try testing.expectEqualStrings("A_B_C", result1);

    // Test that first context takes precedence
    const result2 = try expand(testing.allocator, "$(VAR_EMPTY)X", &maps);
    defer testing.allocator.free(result2);
    try testing.expectEqualStrings("X", result2);
}

test "expand map reference cascading" {
    // This test mimics the Rust test_map_reference test
    // where we iteratively expand variables that reference each other
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();

    // Initial values (some reference others)
    try env.put("FOO", "bar");
    try env.put("ZOO", "$(FOO)-1");
    try env.put("BLU", "$(ZOO)-2");

    const maps = [_]*const std.StringHashMap([]const u8){&env};

    // Expand ZOO
    const zoo_expanded = try expand(testing.allocator, env.get("ZOO").?, &maps);
    defer testing.allocator.free(zoo_expanded);
    try env.put("ZOO", zoo_expanded);

    // Expand BLU (now ZOO is "bar-1")
    const blu_expanded = try expand(testing.allocator, env.get("BLU").?, &maps);
    defer testing.allocator.free(blu_expanded);

    try testing.expectEqualStrings("bar", env.get("FOO").?);
    try testing.expectEqualStrings("bar-1", env.get("ZOO").?);
    try testing.expectEqualStrings("bar-1-2", blu_expanded);
}

test "expandMaybeAlloc no expansion needed" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const input = "no variables here";
    const result = try expandMaybeAlloc(testing.allocator, input, &maps);

    // Should return the same pointer (no allocation)
    try testing.expectEqual(input.ptr, result.ptr);
}

test "expandMaybeAlloc expansion needed" {
    var env = std.StringHashMap([]const u8).init(testing.allocator);
    defer env.deinit();
    try env.put("VAR_A", "A");

    const maps = [_]*const std.StringHashMap([]const u8){&env};
    const input = "hello $(VAR_A)";
    const result = try expandMaybeAlloc(testing.allocator, input, &maps);
    defer if (result.ptr != input.ptr) testing.allocator.free(@constCast(result));

    try testing.expectEqualStrings("hello A", result);
    try testing.expect(result.ptr != input.ptr);
}
