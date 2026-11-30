const std = @import("std");
const prop = @import("properties_support.zig");
const overlay = @import("properties_overlay.zig");
const listing = @import("properties_listing.zig");

const OverlayOp = overlay.OverlayModality.Op;
const ListingOp = listing.ListingSelection.Op;

const overlay_alphabet = [_]OverlayOp{
    .open_go,
    .open_quick,
    .open_new_folder,
    .open_delete,
    .close,
    .modal_commit,
    .commit_new_folder,
    .confirm_delete,
    .{ .select = 1 },
    .begin_rename,
    .{ .commit_rename = 1 },
    .undo,
    .new_tab,
    .close_tab,
};

const listing_alphabet = [_]ListingOp{
    .{ .create = 4 },
    .{ .remove = 0 },
    .reload,
    .{ .sort = 1 },
    .{ .select = .{ .row = 0, .mode = 0 } },
    .{ .select = .{ .row = 1, .mode = 1 } },
    .{ .move = 1 },
    .begin_rename,
    .{ .commit_rename = 5 },
    .{ .commit_rename = 1 },
    .cancel_rename,
};

test "invariant: every overlay op sequence of length 2 over 14 ops keeps the overlay modal" {
    const runs = try prop.exhaust(overlay.OverlayModality, std.testing.allocator, &overlay_alphabet, 2);
    try std.testing.expectEqual(@as(usize, 196), runs);
}

test "invariant: every listing op sequence of length 2 over 11 ops keeps cursor, selection, and rename consistent" {
    const runs = try prop.exhaust(listing.ListingSelection, std.testing.allocator, &listing_alphabet, 2);
    try std.testing.expectEqual(@as(usize, 121), runs);
}
