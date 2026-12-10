//! A list with a capacity fixed at compile time, stored inline: the one container poomd needs,
//! since it allocates nothing. Running out of capacity is a programmer error, asserted, so a
//! caller checks `full` first wherever its input could fill the list.

const std = @import("std");
const assert = std.debug.assert;

pub fn BoundedArrayType(comptime T: type, comptime capacity: u32) type {
    comptime assert(capacity > 0);

    return struct {
        buffer: [capacity]T,
        count: u32,

        const BoundedArray = @This();

        pub const empty = BoundedArray{ .buffer = undefined, .count = 0 };

        pub fn slice(array: *const BoundedArray) []const T {
            assert(array.count <= capacity);
            return array.buffer[0..array.count];
        }

        pub fn slice_mutable(array: *BoundedArray) []T {
            assert(array.count <= capacity);
            return array.buffer[0..array.count];
        }

        pub fn get(array: *BoundedArray, index: u32) *T {
            assert(index < array.count);
            return &array.buffer[index];
        }

        pub fn full(array: *const BoundedArray) bool {
            assert(array.count <= capacity);
            return array.count == capacity;
        }

        pub fn push(array: *BoundedArray, item: T) void {
            assert(array.count < capacity);
            array.buffer[array.count] = item;
            array.count += 1;
            assert(array.count <= capacity);
        }

        /// Removes the item at `index` in constant time, moving the last item into its place.
        pub fn swap_remove(array: *BoundedArray, index: u32) T {
            assert(index < array.count);
            const item = array.buffer[index];
            array.count -= 1;
            array.buffer[index] = array.buffer[array.count];
            assert(array.count < capacity);
            return item;
        }

        /// Removes the item at `index` and keeps the order of the rest.
        pub fn ordered_remove(array: *BoundedArray, index: u32) T {
            assert(index < array.count);
            const item = array.buffer[index];
            std.mem.copyForwards(
                T,
                array.buffer[index .. array.count - 1],
                array.buffer[index + 1 .. array.count],
            );
            array.count -= 1;
            assert(array.count < capacity);
            return item;
        }

        pub fn clear(array: *BoundedArray) void {
            assert(array.count <= capacity);
            array.count = 0;
        }
    };
}

test "BoundedArrayType: push, remove and clear keep count and order" {
    // Every operation, checked against what a plain list would hold after it.
    var array = BoundedArrayType(u32, 4).empty;
    try std.testing.expectEqual(0, array.slice().len);
    for (0..4) |value| array.push(@intCast(value));
    try std.testing.expect(array.full());
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, array.slice());

    try std.testing.expectEqual(1, array.swap_remove(1));
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 2 }, array.slice());
    try std.testing.expectEqual(0, array.ordered_remove(0));
    try std.testing.expectEqualSlices(u32, &.{ 3, 2 }, array.slice());
    try std.testing.expectEqual(2, array.ordered_remove(1));
    try std.testing.expectEqualSlices(u32, &.{3}, array.slice());

    array.get(0).* = 9;
    try std.testing.expectEqualSlices(u32, &.{9}, array.slice());
    array.clear();
    try std.testing.expect(!array.full());
    try std.testing.expectEqual(0, array.slice().len);
}
