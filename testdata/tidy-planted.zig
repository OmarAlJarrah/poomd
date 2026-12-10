//! Plants for tidy (src/tidy.zig): its rules broken on purpose, each on a line that ends by
//! naming the finding it must draw, so that a rule that stopped recognizing anything fails its
//! test instead of passing a clean tree. A plant for a limit breaks it by one, so that a limit
//! moved by one fails the test too. The hyphen in this file's name is the plant for snake_case
//! file names, and the long function, which holds one assertion where two are due, the one for
//! assertion density. The test adds the two plants this file does not hold: a line that is not
//! UTF-8, and a main.zig that imports nothing. Only that test reads this file, and nothing
//! compiles it.

// This comment ends in column one hundred and one, one past the limit on a line. draws: line_columns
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
    // One assertion, one fewer than the two a function needs on average.
    assert(true);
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
