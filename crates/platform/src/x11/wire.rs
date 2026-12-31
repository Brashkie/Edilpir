//! Los mensajes de X11: la conexión, las peticiones que se usan y lo que llega. Los
//! números van en el orden de bytes que se pide al conectar, siempre el menor primero.

use std::io::{Read, Write};
use std::path::PathBuf;

// Propiedades y tipos que todos los servidores conocen por su número.
pub const ATOM: u32 = 4;
pub const RESOURCE_MANAGER: u32 = 23;
pub const STRING: u32 = 31;
pub const WM_NAME: u32 = 39;
pub const WM_CLASS: u32 = 67;

pub const KEY_PRESS: u8 = 2;
pub const KEY_RELEASE: u8 = 3;
pub const BUTTON_PRESS: u8 = 4;
pub const BUTTON_RELEASE: u8 = 5;
pub const MOTION: u8 = 6;
pub const FOCUS_OUT: u8 = 10;
pub const EXPOSE: u8 = 12;
pub const CONFIGURE: u8 = 22;
pub const SELECTION: u8 = 31;
pub const CLIENT_MESSAGE: u8 = 33;
pub const MAPPING: u8 = 34;
const GENERIC: u8 = 35;

/// Lo que pide saber la ventana: teclas, botones, movimiento, tamaño y qué redibujar.
const EVENTS: u32 = 0x1 | 0x2 | 0x4 | 0x8 | 0x40 | 0x8000 | 0x2_0000 | 0x20_0000;

/// Más de esto no es un mensaje, sino una conversación que se ha perdido.
const LONGEST: usize = 64 << 20;

fn short(data: &[u8], at: usize) -> u16 {
    data.get(at..at + 2).map_or(0, |b| u16::from_le_bytes([b[0], b[1]]))
}

fn long(data: &[u8], at: usize) -> u32 {
    data.get(at..at + 4).map_or(0, |b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
}

/// Mensaje del servidor: 32 bytes y, en las respuestas, lo que siga. Lo que falta se lee
/// como cero.
#[derive(Clone, Debug)]
pub struct Packet(Vec<u8>);

impl Packet {
    /// `None` si se ha cortado la conexión.
    pub fn read(input: &mut impl Read) -> Option<Packet> {
        let mut data = vec![0; 32];
        input.read_exact(&mut data).ok()?;
        if matches!(data[0] & 0x7F, 1 | GENERIC) {
            let more = long(&data, 4) as usize * 4;
            if more > LONGEST {
                return None;
            }
            data.resize(32 + more, 0);
            input.read_exact(&mut data[32..]).ok()?;
        }
        Some(Packet(data))
    }

    /// Sin la señal de que lo envía otro programa.
    pub fn kind(&self) -> u8 {
        self.0[0] & 0x7F
    }

    /// Respuesta o fallo de una petición; lo demás son eventos.
    pub fn is_answer(&self) -> bool {
        self.0[0] < 2
    }

    pub fn is_error(&self) -> bool {
        self.0[0] == 0
    }

    /// De qué petición es.
    pub fn number(&self) -> u16 {
        self.short(2)
    }

    pub fn failure(&self) -> String {
        format!("el servidor gráfico ha rechazado una petición (error {}, petición {})", self.0[1], self.0[10])
    }

    pub fn byte(&self, at: usize) -> u8 {
        self.0.get(at).copied().unwrap_or(0)
    }

    pub fn short(&self, at: usize) -> u16 {
        short(&self.0, at)
    }

    pub fn long(&self, at: usize) -> u32 {
        long(&self.0, at)
    }

    pub fn extra(&self) -> &[u8] {
        &self.0[32..]
    }
}

/// Lo que cuenta el servidor al conectar.
#[derive(Clone, Debug, PartialEq)]
pub struct Setup {
    /// El primer número libre y lo que hay entre uno y el siguiente.
    pub first_id: (u32, u32),
    /// Tamaño mayor de una petición, en grupos de cuatro bytes.
    pub longest: usize,
    /// Si los píxeles van con el byte mayor primero.
    pub swapped: bool,
    pub keycodes: (u8, u8),
    pub root: u32,
    pub screen: (usize, usize),
    /// Formato `0x00RRGGBB` de 32 bits.
    pub visual: u32,
    pub depth: u8,
}

impl Setup {
    /// De la respuesta entera, con sus ocho primeros bytes.
    fn read(data: &[u8], screen: usize) -> Result<Setup, String> {
        const CUT: &str = "la respuesta del servidor gráfico está incompleta";
        let byte = |at: usize| data.get(at).copied().ok_or(CUT);
        let (screens, formats) = (byte(28)? as usize, byte(29)? as usize);
        let mut at = 40 + (short(data, 24) as usize).next_multiple_of(4);
        let wide = |depth: u8| (0..formats).any(|i| byte(at + 8 * i) == Ok(depth) && byte(at + 8 * i + 1) == Ok(32));
        let wide: Vec<u8> = [24, 32].into_iter().filter(|&d| wide(d)).collect();
        at += 8 * formats;
        let mut found = None;
        for i in 0..screens {
            let start = at;
            let depths = byte(at + 39)?;
            at += 40;
            let mut visuals = Vec::new();
            for _ in 0..depths {
                let depth = byte(at)?;
                let count = short(data, at + 2) as usize;
                at += 8;
                byte((at + 24 * count).saturating_sub(1))?;
                for v in 0..count {
                    let v = at + 24 * v;
                    let masks = [long(data, v + 8), long(data, v + 12), long(data, v + 16)];
                    // Color directo.
                    if byte(v + 4)? == 4 && wide.contains(&depth) && masks == [0xFF_0000, 0xFF00, 0xFF] {
                        visuals.push((depth, long(data, v)));
                    }
                }
                at += 24 * count;
            }
            if i == screen || i == 0 {
                // Mejor el de la pantalla, y si no uno sin transparencia.
                let own = long(data, start + 32);
                visuals.sort_by_key(|&(depth, id)| (id != own, depth));
                found = Some((start, visuals.first().copied()));
            }
            if i == screen {
                break;
            }
        }
        let (start, visual) = found.ok_or(CUT)?;
        let (depth, visual) = visual.ok_or("la pantalla no tiene color de 24 bits")?;
        let mask = long(data, 16);
        Ok(Setup {
            first_id: (long(data, 12), mask.isolate_lowest_one()),
            longest: (short(data, 26) as usize).max(4096),
            swapped: byte(30)? != 0,
            keycodes: (byte(34)?.max(8), byte(35)?.max(8)),
            root: long(data, start),
            screen: (short(data, start + 20) as usize, short(data, start + 22) as usize),
            visual,
            depth,
        })
    }
}

/// Peticiones, que se juntan y se envían de una vez.
pub struct Out {
    stream: Box<dyn Write>,
    buffer: Vec<u8>,
    sent: u16,
    next: u32,
    step: u32,
}

/// Con más que esto se envía sin esperar.
const FULL: usize = 1 << 18;

impl Out {
    pub fn new(stream: Box<dyn Write>, (next, step): (u32, u32)) -> Out {
        Out { stream, buffer: Vec::new(), sent: 0, next, step }
    }

    /// Un número para algo nuevo.
    pub fn id(&mut self) -> u32 {
        self.next += self.step;
        self.next - self.step
    }

    /// Número de la última petición.
    pub fn sent(&self) -> u16 {
        self.sent
    }

    pub fn flush(&mut self) -> std::io::Result<()> {
        let done = self.stream.write_all(&self.buffer).and_then(|()| self.stream.flush());
        self.buffer.clear();
        done
    }

    /// Una petición: su código, el byte que lo acompaña, sus números y sus datos.
    fn ask(&mut self, code: u8, detail: u8, numbers: &[u32], data: &[u8]) {
        let words = 1 + numbers.len() + data.len().div_ceil(4);
        assert!(words <= u16::MAX as usize);
        self.buffer.extend([code, detail]);
        self.buffer.extend((words as u16).to_le_bytes());
        self.buffer.extend(numbers.iter().flat_map(|n| n.to_le_bytes()));
        self.buffer.extend(data);
        self.buffer.resize(self.buffer.len().next_multiple_of(4), 0);
        self.sent = self.sent.wrapping_add(1);
    }

    pub fn create_window(&mut self, id: u32, setup: &Setup, colormap: u32, (w, h): (usize, usize)) {
        // Sin fondo, para que no parpadee; al crecer, la imagen se queda arriba.
        const VALUES: u32 = 0x1 | 0x8 | 0x10 | 0x800 | 0x2000;
        let size = pair(w as u16, h as u16);
        let numbers = [id, setup.root, 0, size, pair(0, 1), setup.visual, VALUES, 0, 0, 1, EVENTS, colormap];
        self.ask(1, setup.depth, &numbers, &[]);
    }

    pub fn create_colormap(&mut self, id: u32, root: u32, visual: u32) {
        self.ask(78, 0, &[id, root, visual], &[]);
    }

    pub fn create_context(&mut self, id: u32, window: u32) {
        // Sin avisos de lo que no se ha podido copiar.
        self.ask(55, 0, &[id, window, 0x1_0000, 0], &[]);
    }

    pub fn destroy(&mut self, window: u32) {
        self.ask(4, 0, &[window], &[]);
    }

    pub fn map(&mut self, window: u32) {
        self.ask(8, 0, &[window], &[]);
    }

    pub fn intern(&mut self, name: &str) {
        self.ask(16, 0, &[name.len() as u32], name.as_bytes());
    }

    /// `bits` es el tamaño de cada elemento.
    pub fn set_property(&mut self, window: u32, name: u32, kind: u32, bits: u8, data: &[u8]) {
        let count = data.len() / (bits as usize / 8);
        self.ask(18, 0, &[window, name, kind, bits as u32, count as u32], data);
    }

    pub fn get_property(&mut self, window: u32, name: u32, take: bool) {
        self.ask(20, take as u8, &[window, name, 0, 0, 1 << 20], &[]);
    }

    pub fn convert(&mut self, window: u32, selection: u32, target: u32, property: u32, time: u32) {
        self.ask(24, 0, &[window, selection, target, property, time], &[]);
    }

    /// Mensaje para otro programa.
    pub fn send_message(&mut self, to: u32, kind: u32, data: &[u32; 5]) {
        let [a, b, c, d, e] = *data;
        self.ask(25, 0, &[to, 0, CLIENT_MESSAGE as u32 | 32 << 8, to, kind, a, b, c, d, e], &[]);
    }

    pub fn open_font(&mut self, id: u32, name: &str) {
        self.ask(45, 0, &[id, name.len() as u32], name.as_bytes());
    }

    /// Un dibujo de la letra de punteros y su máscara, que es el siguiente. Negro con
    /// borde blanco.
    pub fn create_pointer(&mut self, id: u32, font: u32, shape: u16) {
        self.ask(94, 0, &[id, font, font, pair(shape, shape + 1), 0, 0xFFFF_0000, 0xFFFF_FFFF], &[]);
    }

    /// Uno en el que no se ve nada: un punto que tampoco se pinta.
    pub fn create_empty_pointer(&mut self, id: u32, window: u32) {
        let (dot, context) = (self.id(), self.id());
        self.ask(53, 1, &[dot, window, pair(1, 1)], &[]);
        self.create_context(context, dot);
        self.ask(70, 0, &[dot, context, 0, pair(1, 1)], &[]);
        self.ask(93, 0, &[id, dot, dot, 0, 0, 0, 0], &[]);
    }

    /// Lleva el puntero a un punto de la ventana.
    pub fn move_pointer(&mut self, window: u32, x: i32, y: i32) {
        self.ask(41, 0, &[0, window, 0, 0, pair(x as u16, y as u16)], &[]);
    }

    pub fn set_pointer(&mut self, window: u32, pointer: u32) {
        self.ask(2, 0, &[window, 0x4000, pointer], &[]);
    }

    pub fn get_keyboard(&mut self, first: u8, count: u8) {
        self.ask(101, 0, &[pair(u16::from_le_bytes([first, count]), 0)], &[]);
    }

    /// Pone una imagen en trozos que quepan en una petición. Si falla el envío lo nota
    /// también el hilo que escucha.
    pub fn put_image(&mut self, window: u32, context: u32, setup: &Setup, pixels: &[u32], width: usize) {
        let room = setup.longest - 6;
        let wide = width.min(room);
        let tall = room / wide;
        let height = pixels.len() / width;
        for y in (0..height).step_by(tall) {
            let h = tall.min(height - y);
            for x in (0..width).step_by(wide) {
                let w = wide.min(width - x);
                self.buffer.extend([72, 2]);
                self.buffer.extend(((6 + w * h) as u16).to_le_bytes());
                let place = [window, context, pair(w as u16, h as u16), pair(x as u16, y as u16), (setup.depth as u32) << 8];
                self.buffer.extend(place.iter().flat_map(|n| n.to_le_bytes()));
                for row in pixels.chunks(width).skip(y).take(h) {
                    let row = &row[x..x + w];
                    let start = self.buffer.len();
                    self.buffer.resize(start + w * 4, 0);
                    let bytes = self.buffer[start..].as_chunks_mut::<4>().0;
                    if setup.swapped {
                        bytes.iter_mut().zip(row).for_each(|(b, p)| *b = p.to_be_bytes());
                    } else {
                        bytes.iter_mut().zip(row).for_each(|(b, p)| *b = p.to_le_bytes());
                    }
                }
                self.sent = self.sent.wrapping_add(1);
                if self.buffer.len() >= FULL {
                    let _ = self.flush();
                }
            }
        }
    }
}

fn pair(low: u16, high: u16) -> u32 {
    low as u32 | (high as u32) << 16
}

// ------------------------------------------------------------------- conectar

/// Qué servidor es: `equipo:número.pantalla`, casi siempre `:0`.
#[derive(Debug, PartialEq)]
struct Address {
    host: String,
    display: u16,
    screen: usize,
}

impl Address {
    fn parse(text: &str) -> Option<Address> {
        let (host, rest) = text.rsplit_once(':')?;
        let (display, screen) = rest.split_once('.').unwrap_or((rest, "0"));
        let (display, screen) = (display.parse().ok()?, screen.parse().ok()?);
        let host = if host == "unix" { "" } else { host };
        Some(Address { host: host.into(), display, screen })
    }
}

/// Por donde se escribe y por donde se lee.
pub type Ends = (Box<dyn Write>, Box<dyn Read + Send>);

#[cfg(unix)]
fn local(address: &Address) -> std::io::Result<Ends> {
    use std::os::unix::net::UnixStream;
    let path = if address.host.is_empty() {
        format!("/tmp/.X11-unix/X{}", address.display)
    } else {
        // En macOS es la ruta entera, con los dos puntos.
        format!("{}:{}", address.host, address.display)
    };
    let stream = UnixStream::connect(&path);
    // Algunos servidores en contenedores solo atienden al nombre sin archivo.
    #[cfg(target_os = "linux")]
    let stream = stream.or_else(|error| {
        use std::os::linux::net::SocketAddrExt;
        let name = std::os::unix::net::SocketAddr::from_abstract_name(path)?;
        UnixStream::connect_addr(&name).map_err(|_| error)
    });
    let stream = stream?;
    Ok((Box::new(stream.try_clone()?), Box::new(stream)))
}

#[cfg(not(unix))]
fn local(_: &Address) -> std::io::Result<Ends> {
    Err(std::io::ErrorKind::Unsupported.into())
}

fn remote(address: &Address) -> std::io::Result<Ends> {
    let port = 6000u16.checked_add(address.display).ok_or(std::io::ErrorKind::InvalidInput)?;
    let stream = std::net::TcpStream::connect((address.host.as_str(), port))?;
    stream.set_nodelay(true)?;
    Ok((Box::new(stream.try_clone()?), Box::new(stream)))
}

/// Conecta con el servidor que dice `display`.
pub fn connect(display: Option<String>) -> Result<(Ends, Setup), String> {
    let display = display.filter(|d| !d.is_empty()).ok_or(
        "no hay ningún servidor gráfico: falta la variable DISPLAY. Con Wayland hace falta XWayland",
    )?;
    let address = Address::parse(&display).ok_or_else(|| format!("no se entiende DISPLAY: {display}"))?;
    let ends = if address.host.is_empty() || address.host.starts_with('/') { local(&address) } else { remote(&address) };
    let (mut out, mut input) = ends.map_err(|e| format!("no se puede conectar con el servidor gráfico {display}: {e}"))?;
    let setup = greet(&mut out, &mut input, &key(address.display), address.screen)?;
    Ok(((out, input), setup))
}

/// Saluda, con la clave de la sesión si la hay, y lee lo que cuenta el servidor.
pub fn greet(out: &mut impl Write, input: &mut impl Read, key: &[u8], screen: usize) -> Result<Setup, String> {
    let name: &[u8] = if key.is_empty() { b"" } else { COOKIE };
    let mut hello = vec![b'l', 0];
    for n in [11, 0, name.len() as u16, key.len() as u16, 0] {
        hello.extend(n.to_le_bytes());
    }
    for part in [name, key] {
        hello.extend(part);
        hello.resize(hello.len().next_multiple_of(4), 0);
    }
    let broken = |e: std::io::Error| format!("el servidor gráfico no responde: {e}");
    out.write_all(&hello).and_then(|()| out.flush()).map_err(broken)?;
    let mut data = vec![0; 8];
    input.read_exact(&mut data).map_err(broken)?;
    data.resize(8 + short(&data, 6) as usize * 4, 0);
    input.read_exact(&mut data[8..]).map_err(broken)?;
    if data[0] != 1 {
        let reason = &data[8..(8 + data[1] as usize).min(data.len())];
        return Err(format!("el servidor gráfico no admite la conexión: {}", String::from_utf8_lossy(reason).trim()));
    }
    Setup::read(&data, screen)
}

const COOKIE: &[u8] = b"MIT-MAGIC-COOKIE-1";

/// La clave de la sesión, o nada si no se encuentra: algunos servidores no la piden.
fn key(display: u16) -> Vec<u8> {
    let home = || std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".Xauthority"));
    let file = std::env::var_os("XAUTHORITY").map(PathBuf::from).or_else(home);
    let data = file.and_then(|f| std::fs::read(f).ok()).unwrap_or_default();
    let host = std::fs::read("/proc/sys/kernel/hostname").unwrap_or_default();
    find_key(&data, host.trim_ascii(), display).unwrap_or_default()
}

/// Busca en el archivo de claves: la de este equipo, una para cualquiera o, si no, la
/// primera de esa pantalla.
fn find_key(mut data: &[u8], host: &[u8], display: u16) -> Option<Vec<u8>> {
    // Aquí el byte mayor va primero.
    fn take<'a>(data: &mut &'a [u8]) -> Option<&'a [u8]> {
        let size = u16::from_be_bytes([*data.first()?, *data.get(1)?]) as usize;
        let part = data.get(2..2 + size)?;
        *data = &data[2 + size..];
        Some(part)
    }
    let display = display.to_string();
    let mut best: Option<(u8, Vec<u8>)> = None;
    while data.len() > 2 {
        let family = [data[0], data[1]];
        data = &data[2..];
        let parts = [take(&mut data), take(&mut data), take(&mut data), take(&mut data)];
        let [Some(owner), Some(number), Some(name), Some(key)] = parts else { break };
        if name != COOKIE || !(number.is_empty() || number == display.as_bytes()) {
            continue;
        }
        let rank = match family {
            [1, 0] if owner == host => 0,
            [0xFF, 0xFF] => 1,
            _ => 2,
        };
        if best.as_ref().is_none_or(|(r, _)| rank < *r) {
            best = Some((rank, key.to_vec()));
        }
    }
    best.map(|(_, key)| key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        let address = |host: &str, display, screen| Some(Address { host: host.into(), display, screen });
        assert_eq!(Address::parse(":0"), address("", 0, 0));
        assert_eq!(Address::parse("unix:1.2"), address("", 1, 2));
        assert_eq!(Address::parse("localhost:10.0"), address("localhost", 10, 0));
        assert_eq!(Address::parse("/private/tmp/x/org.xquartz:0"), address("/private/tmp/x/org.xquartz", 0, 0));
        assert_eq!(Address::parse("nada"), None);
        assert_eq!(Address::parse(":x"), None);
    }

    #[test]
    fn the_key_of_this_computer_wins() {
        let entry = |family: u16, owner: &[u8], number: &[u8], name: &[u8], key: &[u8]| {
            let mut data = family.to_be_bytes().to_vec();
            for part in [owner, number, name, key] {
                data.extend((part.len() as u16).to_be_bytes());
                data.extend(part);
            }
            data
        };
        let mut data = entry(256, b"otro", b"0", COOKIE, b"a");
        data.extend(entry(0xFFFF, b"", b"", COOKIE, b"b"));
        data.extend(entry(256, b"casa", b"1", COOKIE, b"c"));
        data.extend(entry(256, b"casa", b"0", b"OTRA-CLASE", b"d"));
        assert_eq!(find_key(&data, b"casa", 0), Some(b"b".to_vec()));
        data.extend(entry(256, b"casa", b"0", COOKIE, b"e"));
        assert_eq!(find_key(&data, b"casa", 0), Some(b"e".to_vec()));
        // Cortado por cualquier sitio no falla.
        (0..data.len()).for_each(|n| drop(find_key(&data[..n], b"casa", 0)));
        assert_eq!(find_key(&[], b"casa", 0), None);
    }

    #[test]
    fn a_cut_or_random_answer_is_an_error() {
        let mut seed = 9u32;
        for size in 0..3000 {
            let data: Vec<u8> = (0..size % 700)
                .map(|_| {
                    seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    (seed >> 24) as u8 % if size % 2 == 0 { 255 } else { 6 }
                })
                .collect();
            let _ = Setup::read(&data, 0);
        }
    }
}
