//! Archivos: imágenes y proyectos. Se compila aparte del resto del núcleo, siempre
//! con comprobaciones, porque lo que lee puede venir dañado o ser malicioso.

comptime {
    _ = @import("picture.zig");
    _ = @import("project.zig");
    _ = @import("obj.zig");
}

test {
    _ = @import("picture.zig");
    _ = @import("jpeg.zig");
    _ = @import("project.zig");
    _ = @import("obj.zig");
}
