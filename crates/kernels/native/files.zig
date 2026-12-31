//! Archivos: imágenes y proyectos. Se compila aparte del resto del núcleo, siempre
//! con comprobaciones, porque lo que lee puede venir dañado o ser malicioso.

comptime {
    _ = @import("sound.zig");
    _ = @import("picture.zig");
    _ = @import("project.zig");
    _ = @import("obj.zig");
    _ = @import("font.zig");
    _ = @import("type.zig");
    _ = @import("curve.zig");
    _ = @import("movie.zig");
    _ = @import("reel.zig");
    _ = @import("film.zig");
    _ = @import("pack.zig");
}

test {
    _ = @import("sound.zig");
    _ = @import("mp3.zig");
    _ = @import("aac.zig");
    _ = @import("listen.zig");
    _ = @import("tones.zig");
    _ = @import("celt.zig");
    _ = @import("opus.zig");
    _ = @import("vorbis.zig");
    _ = @import("ogg.zig");
    _ = @import("mp4.zig");
    _ = @import("h264.zig");
    _ = @import("vp9.zig");
    _ = @import("av1.zig");
    _ = @import("webm.zig");
    _ = @import("print264.zig");
    _ = @import("pack.zig");
    _ = @import("flac.zig");
    _ = @import("picture.zig");
    _ = @import("jpeg.zig");
    _ = @import("project.zig");
    _ = @import("obj.zig");
    _ = @import("font.zig");
    _ = @import("type.zig");
    _ = @import("curve.zig");
    _ = @import("movie.zig");
    _ = @import("reel.zig");
    _ = @import("film.zig");
}
