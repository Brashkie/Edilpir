//! De las teclas de X11 a las de Edilpir. El servidor da un número por tecla y una tabla
//! con los símbolos que escribe sola, con mayúsculas y con AltGr. Las tildes que se
//! pulsan antes que la letra se juntan aquí.

use crate::Key;

pub const SHIFT: u16 = 0x1;
const CAPS: u16 = 0x2;
pub const CONTROL: u16 = 0x4;
const ALT: u16 = 0x8;
/// Lo habitual en todos los escritorios.
const NUM_LOCK: u16 = 0x10;
const SUPER: u16 = 0x40;
const ALT_GR: u16 = 0x80;

/// Lo que da una pulsación.
#[derive(Debug, Default, PartialEq)]
pub struct Typed {
    pub key: Option<Key>,
    pub letter: Option<char>,
}

#[derive(Default)]
pub struct Keyboard {
    first: u8,
    /// Símbolos por tecla.
    each: usize,
    symbols: Vec<u32>,
    /// Tilde que espera a su letra.
    accent: Option<u32>,
}

impl Keyboard {
    pub fn learn(&mut self, first: u8, each: usize, symbols: Vec<u32>) {
        (self.first, self.each, self.symbols) = (first, each, symbols);
    }

    fn symbol(&self, code: u8, column: usize) -> u32 {
        let row = code.checked_sub(self.first).map_or(usize::MAX, usize::from);
        if column >= self.each || row >= self.symbols.len() {
            return 0;
        }
        self.symbols.get(row * self.each + column).copied().unwrap_or(0)
    }

    /// Su tecla al soltarla, sin tocar la tilde que espera.
    pub fn release(&mut self, code: u8, state: u16) -> Option<Key> {
        let accent = self.accent.take();
        let key = self.press(code, state & !(ALT | SUPER | ALT_GR)).key;
        self.accent = accent;
        key
    }

    pub fn press(&mut self, code: u8, state: u16) -> Typed {
        // Con dos idiomas de teclado, las columnas 3 y 4 son del segundo.
        let group = (state >> 13 & 3) as usize;
        let start = if group == 1 && self.symbol(code, 2) != 0 { 2 } else { 0 };
        let plain = self.symbol(code, start);
        let upper = match self.symbol(code, start + 1) {
            0 => plain,
            own => own,
        };
        let mut key = pad(plain, upper, state).or_else(|| named(plain)).or_else(|| character(plain));
        // Un teclado sin letras latinas, o con las cifras en mayúsculas.
        if key.is_none() {
            key = [upper, self.symbol(code, 0), self.symbol(code, 2)].into_iter().find_map(character);
        }
        if state & (ALT | SUPER) != 0 {
            // Las combinaciones con Alt son del escritorio.
            return Typed::default();
        }
        let shifted = state & SHIFT != 0;
        let symbol = if state & ALT_GR != 0 {
            match self.symbol(code, 4 + shifted as usize) {
                0 => self.symbol(code, 4),
                own => own,
            }
        } else if let Some(Key::Pad(digit)) = key {
            digit as u32
        } else {
            // El bloqueo de mayúsculas solo cambia las letras.
            let letter = text(plain).is_some_and(char::is_alphabetic);
            if shifted != (state & CAPS != 0 && letter) { upper } else { plain }
        };
        // AltGr escribe: no es el atajo de la tecla sola.
        if state & ALT_GR != 0 && self.symbol(code, 4) != 0 {
            key = None;
        }
        if state & CONTROL != 0 {
            return Typed { key, letter: None };
        }
        Typed { key, letter: self.compose(symbol) }
    }

    /// La letra que se escribe, contando con la tilde de antes.
    fn compose(&mut self, symbol: u32) -> Option<char> {
        if (0xFE50..0xFE70).contains(&symbol) {
            self.accent = Some(symbol);
            return None;
        }
        let letter = text(symbol)?;
        let Some(accent) = self.accent.take() else { return Some(letter) };
        let (alone, from, to) = match accent {
            0xFE50 => ('`', "aeiouAEIOU", "àèìòùÀÈÌÒÙ"),
            0xFE51 => ('´', "aeiouyAEIOUYcC", "áéíóúýÁÉÍÓÚÝçÇ"),
            0xFE52 => ('^', "aeiouAEIOU", "âêîôûÂÊÎÔÛ"),
            0xFE53 => ('~', "anoANO", "ãñõÃÑÕ"),
            0xFE57 => ('¨', "aeiouyAEIOU", "äëïöüÿÄËÏÖÜ"),
            0xFE58 => ('°', "aA", "åÅ"),
            0xFE5B => ('¸', "cC", "çÇ"),
            _ => return Some(letter),
        };
        if letter == ' ' {
            return Some(alone);
        }
        let joined = from.chars().zip(to.chars()).find(|(f, _)| *f == letter).map(|(_, t)| t);
        joined.or(Some(letter))
    }
}

/// Lo que escribe un símbolo.
fn text(symbol: u32) -> Option<char> {
    match symbol {
        0x20..=0x7E | 0xA0..=0xFF => char::from_u32(symbol),
        0x20AC => Some('€'),
        0x0100_0100..=0x0110_FFFF => char::from_u32(symbol - 0x0100_0000),
        0xFFAA => Some('*'),
        0xFFAB => Some('+'),
        0xFFAD => Some('-'),
        0xFFAF => Some('/'),
        _ => None,
    }
}

/// Teclas por su nombre, también las del teclado numérico sin bloquear.
fn named(symbol: u32) -> Option<Key> {
    Some(match symbol {
        0xFF08 => Key::Backspace,
        0xFF09 | 0xFE20 => Key::Tab,
        0xFF0D | 0xFF8D => Key::Enter,
        0xFF1B => Key::Escape,
        0x20 | 0xA0 => Key::Space,
        0xFFE1 | 0xFFE2 => Key::Shift,
        0xFF50 | 0xFF95 => Key::Home,
        0xFF55 | 0xFF9A => Key::PageUp,
        0xFF56 | 0xFF9B => Key::PageDown,
        0xFF57 | 0xFF9C => Key::End,
        0xFF51 | 0xFF96 => Key::Left,
        0xFF52 | 0xFF97 => Key::Up,
        0xFF53 | 0xFF98 => Key::Right,
        0xFF54 | 0xFF99 => Key::Down,
        0xFFFF | 0xFF9F => Key::Delete,
        0xFFBF => Key::F2,
        0xFFC0 => Key::F3,
        0xFFC1 => Key::F4,
        0xFFC2 => Key::F5,
        0xFFC9 => Key::F12,
        0xFFAB => Key::Char('+'),
        0xFFAD => Key::Char('-'),
        _ => return None,
    })
}

/// Cifras del teclado numérico, si está bloqueado para ellas.
fn pad(plain: u32, upper: u32, state: u16) -> Option<Key> {
    let digit = |symbol| match symbol {
        0xFFB0..=0xFFB9 => Some(Key::Pad((b'0' + (symbol - 0xFFB0) as u8) as char)),
        0xFFAC | 0xFFAE => Some(Key::Pad('.')),
        _ => None,
    };
    // Mayúsculas lo invierte.
    let locked = (state & NUM_LOCK != 0) != (state & SHIFT != 0);
    digit(plain).or_else(|| digit(upper).filter(|_| locked))
}

fn character(symbol: u32) -> Option<Key> {
    Some(Key::Char(match char::from_u32(symbol)? {
        c if c.is_ascii_alphanumeric() => c.to_ascii_uppercase(),
        // La coma también separa decimales.
        '.' | ',' => '.',
        c @ ('-' | '+') => c,
        '=' => '+',
        _ => return None,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Unas teclas de un teclado español: a, 2, ´, ñ, 7 numérico, e y espacio.
    fn spanish() -> Keyboard {
        let mut keyboard = Keyboard::default();
        let rows = [
            [0x61, 0x41, 0x61, 0x41, 0xE6, 0xC6],
            [0x32, 0x22, 0x32, 0x22, 0x40, 0],
            [0xFE51, 0xFE57, 0xFE51, 0xFE57, 0x7B, 0],
            [0xF1, 0xD1, 0xF1, 0xD1, 0, 0],
            [0xFF95, 0xFFB7, 0xFF95, 0xFFB7, 0, 0],
            [0x65, 0x45, 0x65, 0x45, 0x20AC, 0],
            [0x20, 0, 0x20, 0, 0, 0],
        ];
        keyboard.learn(10, 6, rows.concat());
        keyboard
    }

    fn typed(key: impl Into<Option<Key>>, letter: impl Into<Option<char>>) -> Typed {
        Typed { key: key.into(), letter: letter.into() }
    }

    #[test]
    fn letters_shortcuts_and_symbols() {
        let mut k = spanish();
        assert_eq!(k.press(10, 0), typed(Key::Char('A'), 'a'));
        assert_eq!(k.press(10, SHIFT), typed(Key::Char('A'), 'A'));
        assert_eq!(k.press(10, CAPS), typed(Key::Char('A'), 'A'));
        assert_eq!(k.press(10, CAPS | SHIFT), typed(Key::Char('A'), 'a'));
        assert_eq!(k.press(10, CONTROL), typed(Key::Char('A'), None));
        assert_eq!(k.press(10, ALT), Typed::default());
        assert_eq!(k.press(11, SHIFT), typed(Key::Char('2'), '"'));
        assert_eq!(k.press(11, CAPS), typed(Key::Char('2'), '2'));
        assert_eq!(k.press(11, ALT_GR), typed(None, '@'));
        assert_eq!(k.press(15, ALT_GR), typed(None, '€'));
        assert_eq!(k.press(13, SHIFT), typed(None, 'Ñ'));
        assert_eq!(k.press(16, 0), typed(Key::Space, ' '));
        // Fuera de la tabla.
        assert_eq!((k.press(9, 0), k.press(200, 0)), (Typed::default(), Typed::default()));
    }

    #[test]
    fn accents_wait_for_their_letter() {
        let mut k = spanish();
        assert_eq!(k.press(12, 0), Typed::default());
        assert_eq!(k.press(10, 0).letter, Some('á'));
        assert_eq!(k.press(10, 0).letter, Some('a'));
        k.press(12, SHIFT);
        assert_eq!(k.press(15, SHIFT).letter, Some('Ë'));
        k.press(12, 0);
        assert_eq!(k.press(16, 0).letter, Some('´'));
        k.press(12, 0);
        assert_eq!(k.press(11, 0).letter, Some('2'));
    }

    #[test]
    fn the_pad_depends_on_its_lock() {
        let mut k = spanish();
        assert_eq!(k.press(14, 0), typed(Key::Home, None));
        assert_eq!(k.press(14, NUM_LOCK), typed(Key::Pad('7'), '7'));
        assert_eq!(k.press(14, NUM_LOCK | SHIFT), typed(Key::Home, None));
    }
}
