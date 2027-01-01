//! Los iconos. Cada uno se describe con trazos sobre una cuadrícula de 16 por 16 y se
//! dibuja con bordes suaves al tamaño que haga falta.
//!
//! La descripción es una lista de órdenes: `l` línea por varios puntos, `o` círculo
//! (centro y radio), `d` disco, `a` arco (centro, radio, y desde y hasta qué ángulo, en
//! grados, con el eje vertical hacia abajo), y `f` polígono convexo relleno.

const std = @import("std");
const interface = @import("ui.zig");
const F2 = [2]f32;

pub const Icon = enum(u32) {
    none,
    select,
    move,
    rotate,
    scale,
    cube,
    sphere,
    cylinder,
    cone,
    torus,
    plane,
    edit,
    brush,
    bone,
    material,
    wrench,
    physics,
    world,
    uv,
    eye,
    eye_off,
    search,
    right,
    down,
    up,
    plus,
    play,
    stop,
    camera,
    light,
    image,
    file,
    folder,
    save,
    export_,
    undo,
    redo,
    trash,
    copy,
    grid,
    extrude,
    inset,
    bevel,
    loop,
    knife,
    face,
    merge,
    all,
    exit,
    box,
    key,
    inflate,
    smooth,
    flatten,
    pinch,
    grab,
    layer,
    crease,
    vertex,
    edge,
    spark,
    film,
    nodes,
    floor,
    pencil,
    frame,
    close,
    clean,
    dots,
    panes,
    join,
    subtract,
    common,
    hair,
    comb,
    cut,
    longer,
    lift,
    particles,
    clones,
    letter,
    shatter,
    curve,
    vase,
    star,
    capsule,
    tube,
    spring,
    stairs,
    terrain,
    reduce,
    remesh,
    bridge,
    ball,
    shelf,
    gear,
    grow,
    shrink,
    invert,
    ring_,
    linked,
    relax,
    flip,
    outward,
    separate,
    soft,
    drop,
    fit,
    scrape,
    twist,
    magnet,
    first,
    last,
    pause,
    pad,
    code,
    warning,

    fn drawing(comptime i: Icon) []const u8 {
        return switch (i) {
            .none => "",
            .select => "f 4 2 12 9 8.2 9.6; l 4 2 4 13 7 10.4 9 14.2",
            .move => "l 8 2 8 14; l 2 8 14 8; l 6 4 8 2 10 4; l 6 12 8 14 10 12; l 4 6 2 8 4 10; l 12 6 14 8 12 10",
            .rotate => "a 8 8 5.5 -60 210; l 11.2 6 10.6 3 13.8 2.6",
            .scale => "l 2 9 2 14 7 14; l 7 2 14 2 14 9; l 14 2 6.5 9.5; l 2 9 7 9 7 14",
            .cube => "l 8 1.5 14 4.7 14 11.3 8 14.5 2 11.3 2 4.7 8 1.5; l 2 4.7 8 8 14 4.7; l 8 8 8 14.5",
            .sphere => "o 8 8 6; a 8 4 7.5 40 140; a 14 8 7.5 140 220",
            .cylinder => "a 8 12 5 10 170; l 3 4 3 12.6; l 13 4 13 12.6; l 3 4 5 2.6 8 2.2 11 2.6 13 4 11 5.4 8 5.8 5 5.4 3 4",
            .cone => "l 8 1.5 2.5 12 5 13.8 8 14.3 11 13.8 13.5 12 8 1.5",
            .torus => "o 8 8 6.2; o 8 8 2.4",
            .plane => "l 5 4.5 14.5 4.5 11 11.5 1.5 11.5 5 4.5",
            .edit => "l 3 3 13 3 13 13 3 13 3 3; d 3 3 1.8; d 13 3 1.8; d 13 13 1.8; d 3 13 1.8",
            .brush => "l 14 2 8 8.5; l 12.5 1.8 7 8; f 7 8 9 9.6 7.5 13 2 14 4 10",
            .bone => "l 4.6 11.4 11.4 4.6; o 3.6 10.6 1.7; o 5.4 12.4 1.7; o 10.6 3.6 1.7; o 12.4 5.4 1.7",
            .material => "o 8 8 6; f 8 2 11 2.8 13 4.8 14 8 13 11.2 11 13.2 8 14",
            .wrench => "l 3 13 9 7; l 3.8 13.8 9.8 7.8; a 11 5 3.4 -20 250",
            .physics => "o 8 5 3; l 8 9.5 8 13.5; l 6 11.6 8 13.6 10 11.6; l 3 15 13 15",
            .world => "o 8 8 6.2; l 1.8 8 14.2 8; a 13 8 7.8 128 232; a 3 8 7.8 -52 52",
            .uv => "l 2 2 14 2 14 14 2 14 2 2; l 6 2 6 14; l 10 2 10 14; l 2 6 14 6; l 2 10 14 10",
            .eye => "l 1.5 8 4 5 8 3.6 12 5 14.5 8 12 11 8 12.4 4 11 1.5 8; d 8 8 2.2",
            .eye_off => "l 1.5 7 4 10 8 11.4 12 10 14.5 7; l 4 10 2.8 12; l 8 11.4 8 13.6; l 12 10 13.2 12",
            .search => "o 6.8 6.8 4.6; l 10.2 10.2 14 14",
            .right => "l 6 4 10.5 8 6 12",
            .down => "l 4 6 8 10.5 12 6",
            .up => "l 4 10 8 5.5 12 10",
            .plus => "l 8 3 8 13; l 3 8 13 8",
            .play => "f 4 2.5 13.5 8 4 13.5",
            .stop => "f 3.5 3.5 12.5 3.5 12.5 12.5 3.5 12.5",
            .camera => "l 1.5 4.5 10 4.5 10 12 1.5 12 1.5 4.5; f 10.5 8.2 14.5 5 14.5 11.4",
            .light => "a 8 6.5 4.4 130 410; l 5.4 10 6 12 10 12 10.6 10; l 6.6 14.2 9.4 14.2",
            .image => "l 1.8 3 14.2 3 14.2 13 1.8 13 1.8 3; d 5 6.2 1.3; l 2 11.6 6 8.4 8.6 10.6 11 7.6 14 10.6",
            .file => "l 3.5 1.8 9.5 1.8 12.5 4.8 12.5 14.2 3.5 14.2 3.5 1.8; l 9.5 1.8 9.5 4.8 12.5 4.8",
            .folder => "l 1.8 3.5 6 3.5 7.6 5.2 14.2 5.2 14.2 13 1.8 13 1.8 3.5",
            .save => "l 2 2 11.5 2 14 4.5 14 14 2 14 2 2; l 5 2 5 6 10.5 6 10.5 2; l 4.5 14 4.5 9 11.5 9 11.5 14",
            .export_ => "l 8 10 8 2; l 5 4.8 8 1.8 11 4.8; l 2.5 9 2.5 14 13.5 14 13.5 9",
            .undo => "l 5.6 2.4 2.4 5.6 5.6 8.8; l 2.4 5.6 10 5.6; a 10 9.4 3.8 -90 90; l 10 13.2 6 13.2",
            .redo => "l 10.4 2.4 13.6 5.6 10.4 8.8; l 13.6 5.6 6 5.6; a 6 9.4 3.8 90 270; l 6 13.2 10 13.2",
            .trash => "l 2.5 4 13.5 4; l 6 4 6 2 10 2 10 4; l 3.8 4 4.6 14.2 11.4 14.2 12.2 4; l 6.6 6.8 6.8 11.6; l 9.4 6.8 9.2 11.6",
            .copy => "l 5.5 5.5 14 5.5 14 14 5.5 14 5.5 5.5; l 3.5 10.5 2 10.5 2 2 10.5 2 10.5 3.5",
            .grid => "l 2 2 14 2 14 14 2 14 2 2; l 8 2 8 14; l 2 8 14 8",
            .extrude => "l 2.5 9 13.5 9 13.5 14 2.5 14 2.5 9; l 8 9 8 1.8; l 5.4 4.2 8 1.6 10.6 4.2",
            .inset => "l 2 2 14 2 14 14 2 14 2 2; l 5.5 5.5 10.5 5.5 10.5 10.5 5.5 10.5 5.5 5.5; l 2 2 5.5 5.5; l 14 14 10.5 10.5; l 14 2 10.5 5.5; l 2 14 5.5 10.5",
            .bevel => "l 2 14 2 8 8 2 14 2 14 14 2 14; l 2 11 11 2",
            .loop => "l 2 3 14 3 14 13 2 13 2 3; f 7.2 3 8.8 3 8.8 13 7.2 13",
            .knife => "l 2 14 6 10; f 5 9 13.5 1.8 14 7 8 12",
            .face => "f 3 4 13 2.5 14 12 2.5 13.5",
            .merge => "l 2 3 6.6 6.9; l 14 3 9.4 6.9; l 8 14.5 8 10; d 8 8 2.2",
            .all => "l 2 5 2 2 5 2; l 11 2 14 2 14 5; l 14 11 14 14 11 14; l 5 14 2 14 2 11; f 5 5 11 5 11 11 5 11",
            .exit => "l 9 2 3 2 3 14 9 14; l 6.5 8 14 8; l 11 5 14 8 11 11",
            .box => "l 2 5 2 2 5 2; l 7 2 9 2; l 11 2 14 2 14 5; l 14 7 14 9; l 14 11 14 14 11 14; l 9 14 7 14; l 5 14 2 14 2 11; l 2 9 2 7",
            .key => "f 8 2 14 8 8 14 2 8",
            .inflate => "a 8 12 5.5 180 360; l 1 12 2.5 12; l 13.5 12 15 12; l 8 9.6 8 2; l 6 3.8 8 1.8 10 3.8",
            .smooth => "l 1 10 3 6.4 5.5 6.4 8 10 10.5 11.4 13 8.6 15 5",
            .flatten => "l 1 11 15 11; l 5 2 5 7.6; l 3.4 6 5 7.8 6.6 6; l 11 2 11 7.6; l 9.4 6 11 7.8 12.6 6",
            .pinch => "l 1.5 8 6 8; l 4 5.8 6.2 8 4 10.2; l 14.5 8 10 8; l 12 5.8 9.8 8 12 10.2; l 8 2 8 14",
            .grab => "a 5 13 5 -90 0; l 10 13 10 6; l 7.6 8 10 5.4 12.4 8; l 1 8 5 8; l 10 3.4 10 1.6",
            .layer => "l 1.5 13 14.5 13; l 3 10 13 10; l 4.5 7 11.5 7; l 8 1.6 8 4.6; l 6.4 3.4 8 5 9.6 3.4",
            .crease => "l 1 6 5 6 8 13 11 6 15 6; l 8 1.6 8 7; l 6.4 5.6 8 7.2 9.6 5.6",
            .vertex => "l 3 13 8 4 13 13; d 8 4 2.6",
            .edge => "l 3 13 13 13; l 3 13 8 3 13 13; l 3 13.4 13 13.4; l 3 12.6 13 12.6",
            .spark => "f 8 1 9.6 6.4 8 8 6.4 6.4; f 8 15 6.4 9.6 8 8 9.6 9.6; f 1 8 6.4 6.4 8 8 6.4 9.6; f 15 8 9.6 9.6 8 8 9.6 6.4",
            .nodes => "l 1.8 2.5 6.3 2.5 6.3 6.5 1.8 6.5 1.8 2.5; l 1.8 9.5 6.3 9.5 6.3 13.5 1.8 13.5 1.8 9.5; l 10.2 6 14.4 6 14.4 10 10.2 10 10.2 6; l 6.3 4.5 8.2 4.5 8.2 11.5 6.3 11.5; l 8.2 8 10.2 8",
            .film => "l 1.8 3 14.2 3 14.2 13 1.8 13 1.8 3; l 4.6 3 4.6 13; l 11.4 3 11.4 13; l 1.8 8 4.6 8; l 11.4 8 14.2 8",
            .floor => "l 1.5 14 14.5 14; l 5 3 11 3 11 9 5 9 5 3; l 8 9.6 8 12.6; l 6.4 11.2 8 12.8 9.6 11.2",
            .pencil => "l 3 13 3.6 10 11.4 2.2 13.8 4.6 6 12.4 3 13; l 9.6 4 12 6.4",
            .frame => "l 2 5 2 2 5 2; l 11 2 14 2 14 5; l 14 11 14 14 11 14; l 5 14 2 14 2 11; o 8 8 2.6",
            .close => "l 4 4 12 12; l 12 4 4 12",
            .clean => "o 8 8 6; l 5 8.4 7.2 10.6 11.2 5.8",
            .dots => "d 3 8 1.4; d 8 8 1.4; d 13 8 1.4",
            .join => "l 2 2 10 2 10 6 14 6 14 14 6 14 6 10 2 10 2 2",
            .subtract => "f 2 2 10 2 10 6 6 6 6 10 2 10; l 10 6 14 6 14 14 6 14 6 10",
            .common => "l 2 2 10 2 10 10 2 10 2 2; l 6 6 14 6 14 14 6 14 6 6; f 6 6 10 6 10 10 6 10",
            .hair => "a 8 15 7.5 200 340; a 9 11 6 180 262; a 13 11 6 180 262; a 5 11 6 180 262",
            .comb => "f 1.5 3 14.5 3 14.5 6 1.5 6; l 2.5 6 2.5 13; l 5.2 6 5.2 13; l 8 6 8 13; l 10.8 6 10.8 13; l 13.5 6 13.5 13",
            .cut => "o 4 12 2.2; o 12 12 2.2; l 5.2 10.2 11.4 1.8; l 10.8 10.2 4.6 1.8",
            .longer => "l 2 14 14 14; l 4 14 4 9; l 12 14 12 9; l 8 14 8 2; l 5.6 4.4 8 1.8 10.4 4.4",
            .lift => "l 1.5 14 14.5 14; a 14 14 10 180 235; l 3 14 3 3; l 1.2 5 3 2.8 4.8 5",
            .particles => "d 8 13 1.8; d 5 9 1.4; d 10.6 9.4 1.4; d 3 4.4 1; d 7.6 5.4 1.1; d 12.6 5.2 1; d 9.6 2 0.8; d 5.4 1.6 0.7",
            .clones => "l 1.5 9 6.5 9 6.5 14 1.5 14 1.5 9; l 9.5 9 14.5 9 14.5 14 9.5 14 9.5 9; l 1.5 1.5 6.5 1.5 6.5 6.5 1.5 6.5 1.5 1.5; f 9.5 1.5 14.5 1.5 14.5 6.5 9.5 6.5",
            .letter => "l 2.5 4.5 2.5 2.5 13.5 2.5 13.5 4.5; l 8 2.5 8 13.5; l 5.8 13.5 10.2 13.5",
            .shatter => "l 2 3 7.5 2 6.5 7 2 8.5 2 3; l 9.5 2 14 3.5 13.5 8 8.5 7 9.5 2; l 2 10.5 7 9 8.5 13.5 3 14 2 10.5; l 9 9 14 10 13 14 10.5 13.5 9 9",
            .curve => "l 2.5 12.5 4 8.5 6.5 7 9 8.8 11.5 8 13.5 3.5; f 1 11 4 11 4 14 1 14; f 12 2 15 2 15 5 12 5; f 6.5 6 9 6 9 8.5 6.5 8.5",
            .vase => "l 5.5 2 6.5 5 3.5 8.5 5 14 11 14 12.5 8.5 9.5 5 10.5 2 5.5 2; l 8 1 8 15",
            .star => "l 8 1.5 9.9 6 14.6 6.3 11 9.4 12.1 14 8 11.4 3.9 14 5 9.4 1.4 6.3 6.1 6 8 1.5",
            .capsule => "a 8 5 3.6 180 360; a 8 11 3.6 0 180; l 4.4 5 4.4 11; l 11.6 5 11.6 11",
            .tube => "l 2.5 4.5 2.5 11.5 5 13.4 8 14 11 13.4 13.5 11.5 13.5 4.5 11 2.6 8 2 5 2.6 2.5 4.5 5 6.4 8 7 11 6.4 13.5 4.5; l 5.5 4.5 8 3.6 10.5 4.5 8 5.4 5.5 4.5",
            .spring => "l 3 2 13 3.6 3 6 13 7.6 3 10 13 11.6 3 14",
            .stairs => "l 2 14 2 11 5 11 5 8 8 8 8 5 11 5 11 2 14 2 14 14 2 14",
            .terrain => "l 1.5 13.5 5.5 5 8 9.5 10.5 3 14.5 13.5 1.5 13.5; l 9 7 10.6 6 12 7",
            .reduce => "l 2 2 14 2 8 14 2 2; l 5 8 11 8; l 8 2 5 8; l 8 2 11 8",
            .remesh => "o 8 8 6.2; l 2.4 5.6 13.6 5.6; l 2.4 10.4 13.6 10.4; l 5.6 2.4 5.6 13.6; l 10.4 2.4 10.4 13.6",
            .bridge => "l 1.5 3 4.5 3 4.5 13 1.5 13 1.5 3; l 14.5 3 11.5 3 11.5 13 14.5 13 14.5 3; l 4.5 5.5 11.5 5.5; l 4.5 10.5 11.5 10.5",
            .ball => "d 8 8 6.2",
            .code => "l 5 4.4 1.6 8 5 11.6; l 11 4.4 14.4 8 11 11.6; l 9.2 3 6.8 13",
            .warning => "l 8 2.2 14.4 13.4 1.6 13.4 8 2.2; l 8 6.2 8 9.6; d 8 11.5 0.9",
            .shelf => "o 4.4 4.6 2.6; d 11.6 4.6 3; o 8 11.4 2.8",
            .gear => "o 8 8 2.2; o 8 8 4.8; l 8 1.2 8 3; l 8 13 8 14.8; l 1.2 8 3 8; l 13 8 14.8 8; l 3.2 3.2 4.5 4.5; l 11.5 11.5 12.8 12.8; l 12.8 3.2 11.5 4.5; l 4.5 11.5 3.2 12.8",
            .grow => "f 6 6 10 6 10 10 6 10; l 8 4.4 8 1.4; l 6.6 2.8 8 1.4 9.4 2.8; l 8 11.6 8 14.6; l 6.6 13.2 8 14.6 9.4 13.2; l 4.4 8 1.4 8; l 2.8 6.6 1.4 8 2.8 9.4; l 11.6 8 14.6 8; l 13.2 6.6 14.6 8 13.2 9.4",
            .shrink => "f 6.4 6.4 9.6 6.4 9.6 9.6 6.4 9.6; l 8 1.4 8 4.6; l 6.6 3.2 8 4.6 9.4 3.2; l 8 14.6 8 11.4; l 6.6 12.8 8 11.4 9.4 12.8; l 1.4 8 4.6 8; l 3.2 6.6 4.6 8 3.2 9.4; l 14.6 8 11.4 8; l 12.8 6.6 11.4 8 12.8 9.4",
            .invert => "l 2 2 14 2 14 14 2 14 2 2; f 2 2 14 2 2 14",
            .ring_ => "l 2 3 14 3; l 2 13 14 13; l 3 3 3 13; l 13 3 13 13; f 5.6 3 6.8 3 6.8 13 5.6 13; f 9.2 3 10.4 3 10.4 13 9.2 13",
            .linked => "l 1.6 6 4.8 2 8 6 1.6 6; f 8.6 9.4 14.4 9.4 14.4 14 8.6 14; l 7 7.4 9 9.2",
            .relax => "l 1 5 3.5 2 6 5.4 8.5 2 11 5.4 13.4 2 15 5; l 1 12.6 4.5 11 8 12 11.5 11 15 12.6; l 8 6.6 8 9.4",
            .flip => "l 1.5 8 14.5 8; l 5 6 5 1.6; l 3.4 3.2 5 1.6 6.6 3.2; l 11 10 11 14.4; l 9.4 12.8 11 14.4 12.6 12.8",
            .outward => "o 8 8 3; l 8 4 8 1.2; l 8 12 8 14.8; l 4 8 1.2 8; l 12 8 14.8 8; l 10.9 5.1 12.9 3.1; l 5.1 10.9 3.1 12.9; l 5.1 5.1 3.1 3.1; l 10.9 10.9 12.9 12.9",
            .separate => "l 1.5 4 6 4 6 12 1.5 12 1.5 4; f 10 4 14.5 4 14.5 12 10 12; l 8 2 8 4; l 8 6 8 8; l 8 10 8 12",
            .soft => "o 8 8 6.4; o 8 8 3.8; d 8 8 1.8",
            .drop => "l 1.5 14 14.5 14; l 4.5 1.6 11.5 1.6 11.5 6.6 4.5 6.6 4.5 1.6; l 8 7.6 8 12.4; l 5.8 10.2 8 12.4 10.2 10.2",
            .fit => "a 8 15 7 190 350; a 8 15 10.4 205 335; l 8 1.4 8 4; l 6.8 2.8 8 4 9.2 2.8",
            .scrape => "l 1 11 15 11; f 3 2 7 5.6 5.6 7.2 2 3.4; l 6 6.2 9 9.6; l 10 8.6 12 7 14 8.6",
            .twist => "a 8 8 6 200 420; a 8 8 3.2 20 250; l 11.6 11 11 13.4 13.4 13.2",
            .magnet => "a 8 7.5 5 180 360; a 8 7.5 1.9 180 360; l 3 7.5 3 13.5 6.1 13.5 6.1 7.5; l 13 7.5 13 13.5 9.9 13.5 9.9 7.5; l 3 10.6 6.1 10.6; l 9.9 10.6 13 10.6",
            .first => "l 3.5 3 3.5 13; f 13 3 5.5 8 13 13",
            .last => "l 12.5 3 12.5 13; f 3 3 10.5 8 3 13",
            .pause => "f 3.8 3 6.8 3 6.8 13 3.8 13; f 9.2 3 12.2 3 12.2 13 9.2 13",
            .pad => "l 4.5 4 11.5 4 14.6 10.4 13 12.6 10.4 10.4 5.6 10.4 3 12.6 1.4 10.4 4.5 4; l 5.6 5.8 5.6 8.6; l 4.2 7.2 7 7.2; d 10.7 7.2 1",
            .panes => "l 2 2 14 2 14 14 2 14 2 2; l 8 2 8 14; l 2 8 14 8; f 9.4 3.4 12.6 3.4 12.6 6.6 9.4 6.6",
        };
    }
};

const Shape = union(enum) {
    line: [2]F2,
    arc: struct { at: F2, radius: f32, from: f32, to: f32 },
    disc: struct { at: F2, radius: f32 },
    fill: []const F2,

    /// Distancia hasta el borde, negativa por dentro de lo relleno.
    fn away(s: Shape, p: F2) f32 {
        switch (s) {
            .line => |l| return interface.segment(p, l[0], l[1]) - pen,
            .disc => |d| return std.math.hypot(p[0] - d.at[0], p[1] - d.at[1]) - d.radius,
            .arc => |c| {
                const d = F2{ p[0] - c.at[0], p[1] - c.at[1] };
                const turn = @mod(std.math.atan2(d[1], d[0]) * (180.0 / std.math.pi) - c.from, 360);
                if (turn <= c.to - c.from) return @abs(std.math.hypot(d[0], d[1]) - c.radius) - pen;
                var best = std.math.inf(f32);
                for ([2]f32{ c.from, c.to }) |end| {
                    const e = end * (std.math.pi / 180.0);
                    best = @min(best, std.math.hypot(d[0] - @cos(e) * c.radius, d[1] - @sin(e) * c.radius));
                }
                return best - pen;
            },
            .fill => |points| {
                // El sentido del polígono no importa: se mira por los dos lados.
                var most = -std.math.inf(f32);
                var least = std.math.inf(f32);
                for (points, 0..) |a, i| {
                    const b = points[(i + 1) % points.len];
                    const d = F2{ b[0] - a[0], b[1] - a[1] };
                    const side = ((p[0] - a[0]) * d[1] - (p[1] - a[1]) * d[0]) / std.math.hypot(d[0], d[1]);
                    most = @max(most, side);
                    least = @min(least, side);
                }
                return @min(most, -least);
            },
        }
    }
};

/// Medio grosor de los trazos.
const pen = 0.62;

/// Lee una descripción al compilar.
fn parse(comptime words: []const u8) []const Shape {
    @setEvalBranchQuota(20_000);
    comptime var shapes: []const Shape = &.{};
    comptime var orders = std.mem.tokenizeScalar(u8, words, ';');
    inline while (comptime orders.next()) |order| {
        comptime var parts = std.mem.tokenizeScalar(u8, order, ' ');
        const kind = comptime parts.next().?[0];
        comptime var n: []const f32 = &.{};
        inline while (comptime parts.next()) |part| n = n ++ [1]f32{comptime std.fmt.parseFloat(f32, part) catch unreachable};
        comptime var points: []const F2 = &.{};
        inline for (0..n.len / 2) |i| points = points ++ [1]F2{.{ n[i * 2], n[i * 2 + 1] }};
        switch (kind) {
            'l' => inline for (1..points.len) |i| {
                shapes = shapes ++ [1]Shape{.{ .line = .{ points[i - 1], points[i] } }};
            },
            'o' => shapes = shapes ++ [1]Shape{.{ .arc = .{ .at = points[0], .radius = n[2], .from = 0, .to = 360 } }},
            'a' => shapes = shapes ++ [1]Shape{.{ .arc = .{ .at = points[0], .radius = n[2], .from = n[3], .to = n[4] } }},
            'd' => shapes = shapes ++ [1]Shape{.{ .disc = .{ .at = points[0], .radius = n[2] } }},
            'f' => shapes = shapes ++ [1]Shape{.{ .fill = points }},
            else => @compileError("orden de dibujo desconocida"),
        }
    }
    return shapes;
}

const table = made: {
    @setEvalBranchQuota(2_000_000);
    const all = std.enums.values(Icon);
    var out: [all.len][]const Shape = undefined;
    for (all, &out) |i, *o| o.* = parse(i.drawing());
    break :made out;
};

pub fn draw(c: interface.Canvas, which: Icon, r: interface.Rect, color: u32) void {
    const shapes = table[@intFromEnum(which)];
    const size: f32 = @floatFromInt(@min(r.w, r.h));
    if (size <= 0 or shapes.len == 0 or r.cut(c.clip).w == 0) return;
    const unit = 16 / size;
    var y: i32 = 0;
    while (y < r.h) : (y += 1) {
        var x: i32 = 0;
        while (x < r.w) : (x += 1) {
            const p = F2{ (@as(f32, @floatFromInt(x)) + 0.5) * unit, (@as(f32, @floatFromInt(y)) + 0.5) * unit };
            var away = std.math.inf(f32);
            for (shapes) |s| away = @min(away, s.away(p));
            const alpha = interface.cover(0.5 - away / unit);
            if (alpha > 0) c.mix(r.x + x, r.y + y, color, alpha);
        }
    }
}
