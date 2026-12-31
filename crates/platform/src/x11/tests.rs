//! La ventana contra un servidor de mentira, que contesta lo justo y guarda la imagen.

use super::*;
use crate::Key;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};

const ROOT: u32 = 0x50;
const VISUAL: u32 = 0x21;
const SOURCE: u32 = 0x900;

/// Lo que ha recibido el servidor.
#[derive(Default)]
struct Seen {
    names: Vec<String>,
    /// Lo último dibujado, por filas de `wide`.
    image: Vec<u32>,
    images: usize,
    messages: Vec<(u32, u32)>,
    title: String,
    pointer: u32,
    /// Veces que se ha llevado el puntero a otro sitio.
    warps: usize,
    destroyed: bool,
}

const WIDE: usize = 300;
const TALL: usize = 200;

fn put(to: &mut Vec<u8>, numbers: &[u32]) {
    to.extend(numbers.iter().flat_map(|n| n.to_le_bytes()));
}

/// La presentación de un servidor con una pantalla de 24 bits.
fn setup() -> Vec<u8> {
    let mut data = vec![1, 0, 11, 0, 0, 0, 0, 0];
    put(&mut data, &[1, 0x20_0000, 0x1F_FFFF, 0]);
    // Nombre de 3 letras, peticiones pequeñas para que haya que trocear, y un formato.
    data.extend([3, 0, 0, 0x10, 1, 1, 0, 0, 32, 32, 10, 13, 0, 0, 0, 0]);
    data.extend(*b"yo!\0");
    data.extend([24, 32, 32, 0, 0, 0, 0, 0]);
    put(&mut data, &[ROOT, 0x30, 0xFF_FFFF, 0, 0]);
    data.extend(2000u16.to_le_bytes());
    data.extend(1000u16.to_le_bytes());
    data.extend([0; 8]);
    put(&mut data, &[VISUAL]);
    data.extend([0, 0, 24, 1]);
    data.extend([24, 0, 1, 0, 0, 0, 0, 0]);
    put(&mut data, &[VISUAL]);
    data.extend([4, 8, 0, 1]);
    put(&mut data, &[0xFF_0000, 0xFF00, 0xFF, 0]);
    let words = (data.len() - 8) / 4;
    data[6..8].copy_from_slice(&(words as u16).to_le_bytes());
    data
}

fn event(kind: u8, detail: u8, numbers: &[u32]) -> Vec<u8> {
    let mut data = vec![kind, detail, 0, 0];
    put(&mut data, numbers);
    data.resize(32, 0);
    data
}

fn at(x: i16, y: i16) -> u32 {
    x as u16 as u32 | (y as u16 as u32) << 16
}

fn serve(mut stream: TcpStream, seen: Arc<Mutex<Seen>>) {
    let mut hello = [0; 12];
    stream.read_exact(&mut hello).unwrap();
    assert_eq!(&hello[..4], [b'l', 0, 11, 0]);
    let mut key = vec![0; [6, 8].iter().map(|&i| (hello[i] as usize).next_multiple_of(4)).sum()];
    stream.read_exact(&mut key).unwrap();
    stream.write_all(&setup()).unwrap();
    let mut number = 0u16;
    let mut head = [0; 4];
    while stream.read_exact(&mut head).is_ok() {
        number = number.wrapping_add(1);
        let mut body = vec![0; u16::from_le_bytes([head[2], head[3]]) as usize * 4 - 4];
        stream.read_exact(&mut body).unwrap();
        let long = |i: usize| u32::from_le_bytes(body[i * 4..i * 4 + 4].try_into().unwrap());
        let mut answer = |detail: u8, fixed: &[u32], extra: &[u8]| {
            let mut data = vec![1, detail];
            data.extend(number.to_le_bytes());
            put(&mut data, &[extra.len().div_ceil(4) as u32]);
            put(&mut data, fixed);
            data.resize(32, 0);
            data.extend(extra);
            data.resize(data.len().next_multiple_of(4), 0);
            stream.write_all(&data).unwrap();
        };
        let mut seen = seen.lock().unwrap();
        match head[0] {
            16 => {
                let name = String::from_utf8(body[4..4 + long(0) as usize].to_vec()).unwrap();
                seen.names.push(name);
                answer(0, &[100 + seen.names.len() as u32 - 1], &[]);
            }
            20 => {
                let data: &[u8] = match long(1) {
                    wire::RESOURCE_MANAGER => b"Xcursor.size:\t24\nXft.dpi:\t144\n",
                    _ => b"file:///casa/mi%20%C3%A1rbol.glb\r\n",
                };
                answer(8, &[wire::STRING, 0, data.len() as u32], data);
            }
            101 => {
                let mut symbols = Vec::new();
                for row in [[0x61, 0x41], [0xFE51, 0], [0xFF0D, 0], [0xFF1B, 0]] {
                    put(&mut symbols, &row);
                }
                answer(2, &[], &symbols);
            }
            18 if long(1) == wire::WM_NAME => {
                seen.title = body[20..20 + long(4) as usize].iter().map(|&b| b as char).collect();
            }
            2 => seen.pointer = long(2),
            4 => seen.destroyed = true,
            25 => seen.messages.push((long(0), long(4))),
            24 => {
                let landing = long(3);
                stream.write_all(&event(wire::SELECTION, 0, &[0, long(0), long(1), long(2), landing])).unwrap();
            }
            72 => {
                let [w, h, x, y] = [8, 10, 12, 14].map(|i| u16::from_le_bytes([body[i], body[i + 1]]) as usize);
                assert_eq!((head[1], body[17], body.len()), (2, 24, 20 + w * h * 4));
                seen.image.resize(WIDE * TALL, 0);
                seen.images += 1;
                for (i, pixel) in body[20..].chunks(4).enumerate() {
                    let place = (y + i / w) * WIDE + x + i % w;
                    seen.image[place] = u32::from_le_bytes(pixel.try_into().unwrap());
                }
            }
            41 => seen.warps += 1,
            1 | 8 | 18 | 45 | 53 | 55 | 70 | 78 | 93 | 94 => {}
            other => panic!("petición {other}"),
        }
    }
}

struct Stage {
    window: Window,
    /// Por donde el servidor manda eventos.
    server: TcpStream,
    seen: Arc<Mutex<Seen>>,
}

fn stage() -> Stage {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let mut stream = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
    let server = listener.accept().unwrap().0;
    let seen = Arc::new(Mutex::new(Seen::default()));
    let (input, own) = (server.try_clone().unwrap(), seen.clone());
    std::thread::spawn(move || serve(input, own));
    let mut out = stream.try_clone().unwrap();
    let setup = wire::greet(&mut out, &mut stream, b"0123456789abcdef", 0).unwrap();
    let read = move || Packet::read(&mut stream);
    let window = Window::with(Box::new(out), read, setup, "Árbol — 1", 200, 100).unwrap();
    Stage { window, server, seen }
}

impl Stage {
    fn send(&mut self, data: Vec<u8>) {
        self.server.write_all(&data).unwrap();
    }

    fn next(&self) -> Event {
        self.window.next_event().unwrap().unwrap()
    }

    /// Espera a que el servidor haya atendido todo.
    fn settle(&self) -> std::sync::MutexGuard<'_, Seen> {
        self.window.atom("listo").unwrap();
        self.seen.lock().unwrap()
    }

    fn name(&self, name: &str) -> u32 {
        let seen = self.seen.lock().unwrap();
        100 + seen.names.iter().position(|n| n == name).unwrap() as u32
    }
}

#[test]
fn the_window_opens_and_shows_the_image() {
    let s = stage();
    assert_eq!((s.window.scale(), s.window.size()), (1.5, (WIDE, 150)));
    assert_eq!(s.next(), Event::Redraw);
    let pixels: Vec<u32> = (0..WIDE * TALL).map(|i| (i as u32).wrapping_mul(2654435761) & 0xFF_FFFF).collect();
    s.window.present(&pixels, WIDE, TALL);
    s.window.set_pointer(Pointer::Text);
    let seen = s.settle();
    assert!(seen.image == pixels);
    // En peticiones de 4096 grupos caben 13 filas.
    assert_eq!(seen.images, TALL.div_ceil(13));
    assert_eq!(seen.title, "Árbol ? 1");
    assert_eq!(seen.pointer, s.window.pointers[3]);
    drop(seen);
    s.window.close();
    assert_eq!(s.window.next_event(), Ok(None));
}

#[test]
fn events_arrive_in_order() {
    let mut s = stage();
    assert_eq!(s.next(), Event::Redraw);
    let none = Modifiers::default();
    let input = |kind, detail, x, y, state| event(kind, detail, &[0, ROOT, 1, 0, 0, at(x, y), state]);
    let mut all = Vec::new();
    all.extend(input(wire::BUTTON_PRESS, 1, 10, 20, 0));
    all.extend(input(wire::MOTION, 0, 11, 20, 0));
    all.extend(input(wire::MOTION, 0, -5, 25, 1));
    all.extend(input(wire::BUTTON_RELEASE, 1, 12, 25, 0));
    all.extend(input(wire::BUTTON_PRESS, 5, 0, 0, 4));
    all.extend(input(wire::BUTTON_RELEASE, 5, 0, 0, 4));
    // La tilde y la a.
    all.extend(input(wire::KEY_PRESS, 11, 0, 0, 0));
    all.extend(input(wire::KEY_PRESS, 10, 0, 0, 0));
    all.extend(event(wire::CONFIGURE, 0, &[0, 0, 0, 0, at(640, 480)]));
    s.send(all);
    let shift = Modifiers { ctrl: false, shift: true };
    let ctrl = Modifiers { ctrl: true, shift: false };
    let wanted = [
        Event::MouseDown { button: Button::Left, x: 10, y: 20, modifiers: none },
        Event::MouseMove { x: -5, y: 25, modifiers: shift },
        Event::MouseUp { button: Button::Left, x: 12, y: 25 },
        Event::Wheel(-1.0, ctrl),
        Event::Key(Key::Char('A'), none),
        Event::Text('á'),
        Event::Redraw,
    ];
    let mut got: Vec<Event> = Vec::new();
    while got.last() != Some(&Event::Redraw) {
        let event = s.next();
        // Según lleguen, los dos movimientos pueden salir juntos o no.
        if matches!((got.last(), &event), (Some(Event::MouseMove { .. }), Event::MouseMove { .. })) {
            got.pop();
        }
        got.push(event);
    }
    assert_eq!(got, wanted);
    assert_eq!(s.window.size(), (640, 480));
    // Avisos de otro hilo y del escritorio.
    let wake = s.window.waker();
    std::thread::spawn(wake).join().unwrap();
    assert_eq!(s.next(), Event::Redraw);
    let close = [1, s.name("WM_PROTOCOLS"), s.name("WM_DELETE_WINDOW")];
    s.send(event(wire::CLIENT_MESSAGE | 0x80, 32, &close));
    assert_eq!(s.next(), Event::CloseRequested);
}

#[test]
fn with_the_pointer_hidden_only_the_movement_counts() {
    let mut s = stage();
    assert_eq!(s.next(), Event::Redraw);
    s.window.set_pointer(Pointer::Hidden);
    let (w, h) = s.window.size();
    let (x, y) = (w as i16 / 2, h as i16 / 2);
    let input = |kind, detail, x, y| event(kind, detail, &[0, ROOT, 1, 0, 0, at(x, y), 0]);
    let mut all = input(wire::MOTION, 0, x, y);
    all.extend(input(wire::MOTION, 0, x + 3, y - 2));
    all.extend(input(wire::KEY_RELEASE, 10, 0, 0));
    // Lejos: vuelve al centro, y ese aviso no cuenta.
    all.extend(input(wire::MOTION, 0, w as i16 - 1, y - 2));
    all.extend(input(wire::MOTION, 0, x, y));
    all.extend(input(wire::MOTION, 0, x + 1, y));
    all.extend(event(wire::FOCUS_OUT, 0, &[0, 1]));
    s.send(all);
    assert_eq!(s.next(), Event::Turn { dx: 3, dy: -2 });
    assert_eq!(s.next(), Event::KeyUp(Key::Char('A')));
    let (mut turned, mut next) = ((0, 0), s.next());
    while let Event::Turn { dx, dy } = next {
        turned = (turned.0 + dx, turned.1 + dy);
        next = s.next();
    }
    assert_eq!((turned, next), ((w as i32 - 1 - x as i32 - 3 + 1, 0), Event::Blur));
    assert_eq!(s.settle().warps, 2);
}

#[test]
fn a_file_can_be_dropped() {
    let mut s = stage();
    assert_eq!(s.next(), Event::Redraw);
    for name in ["XdndEnter", "XdndPosition", "XdndDrop"] {
        s.send(event(wire::CLIENT_MESSAGE | 0x80, 32, &[1, s.name(name), SOURCE, 0, 0, 0, 0]));
    }
    assert_eq!(s.next(), Event::FileDropped("/casa/mi árbol.glb".into()));
    let wanted = [(SOURCE, s.name("XdndStatus")), (SOURCE, s.name("XdndFinished"))];
    assert_eq!(s.settle().messages, wanted);
}

#[test]
fn a_lost_server_is_an_error_and_not_a_wait() {
    let s = stage();
    assert_eq!(s.next(), Event::Redraw);
    s.server.shutdown(std::net::Shutdown::Both).unwrap();
    assert_eq!(s.window.next_event(), Err(CLOSED.into()));
}

#[test]
fn random_messages_do_no_harm() {
    let mut s = stage();
    let mut seed = 7u32;
    for _ in 0..3000 {
        let mut data: Vec<u8> = (0..32)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                (seed >> 24) as u8
            })
            .collect();
        // Ni fallos ni respuestas, que alargan el mensaje.
        data[0] = 2 + data[0] % 33;
        s.send(data);
    }
    let close = [1, s.name("WM_PROTOCOLS"), s.name("WM_DELETE_WINDOW")];
    s.send(event(wire::CLIENT_MESSAGE, 32, &close));
    while s.next() != Event::CloseRequested {}
}

#[test]
fn scale_and_dropped_files_are_read_from_their_text() {
    assert_eq!(scale("Xft.antialias: 1\nXft.dpi:\t192\n"), 2.0);
    assert_eq!((scale(""), scale("Xft.dpi: nada"), scale("Xft.dpi: 1e9")), (1.0, 1.0, 4.0));
    assert_eq!(dropped(b"# nota\r\nfile://equipo/a%2Fb%\r\n"), Some("/a/b%".into()));
    assert_eq!((dropped(b"http://x/y"), dropped(b"file://equipo"), dropped(b"")), (None, None, None));
}

#[test]
fn plain_fonts_go_before_bold_ones() {
    let rank = |name| super::rank(name);
    assert!(rank("NotoSans-Regular.ttf") < rank("DejaVuSans.ttf"));
    assert!(rank("DejaVuSans.ttf") < rank("Otra.ttf"));
    assert!(rank("Otra.ttf") < rank("NotoSans-Bold.ttf"));
    assert_eq!(rank("Inter[opsz,wght].ttf"), Some(1));
    assert_eq!(rank("letra.otf"), None);
}
