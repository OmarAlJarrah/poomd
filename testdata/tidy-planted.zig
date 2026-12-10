//! Plants for tidy (src/tidy.zig): each rule broken once, on purpose, on a line that ends by
//! naming the finding it must draw, so that a rule that stopped recognizing anything fails its
//! test instead of passing a clean tree. The hyphen in this file's name is the plant for
//! snake_case file names, and the long function, which holds no assertion, the one for
//! assertion density. Only that test reads this file; nothing compiles it.

// This comment runs past the hundredth column on purpose, to break the limit on a line. draws: line_columns
// Planted on purpose: a TODO marker. draws: debt
const planted_allocation = std.heap.page_allocator; // draws: allocation
const planted_comment = 1; //draws: comment_spaced
// The plants are named here, so that only the one left unnamed draws function_called.
const planted_uses = .{ plantedName, planted_long, planted_unclosed };

fn plantedName() void { // draws: function_name
    return;
}

fn planted_long() void { // draws: function_lines
    // Seventy-one lines in all, one more than a function may have.
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
    _ = 0;
}

fn planted_unnamed() void { // draws: function_called
    return;
}

// Last, since a function that does not end takes in every line after it.
fn planted_unclosed() void { // draws: function_end
    return;
  }
