//! Root of the ported upstream test suites. `zig build test` runs this module
//! alongside the `cozmic` unit tests; each file mirrors an upstream Rust test
//! file under `.reference/cosmic-text/tests/`.

test {
    _ = @import("regressions.zig");
    _ = @import("decoration_direction.zig");
    _ = @import("decoration_no_reshape.zig");
    _ = @import("decoration_rtl.zig");
    _ = @import("decoration_wrap.zig");
    _ = @import("decoration_x_range.zig");
    _ = @import("direction.zig");
    _ = @import("editor_modified_state.zig");
    _ = @import("ellipsize_rendering.zig");
    _ = @import("fast_path_default_gap.zig");
    _ = @import("memory_footprint.zig");
    _ = @import("renderer_font_system.zig");
    _ = @import("richtext_layout.zig");
    _ = @import("shaping_and_rendering.zig");
    _ = @import("text_decorations.zig");
    _ = @import("variable_font_weight.zig");
    _ = @import("variation_isolation.zig");
    _ = @import("wrap_stability.zig");
    _ = @import("wrap_word_fallback.zig");
}
