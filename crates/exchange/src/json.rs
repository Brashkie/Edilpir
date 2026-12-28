//! Lectura y escritura de JSON.

use std::fmt::Write;

#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(f64),
    Text(String),
    List(Vec<Json>),
    /// En el orden del archivo.
    Object(Vec<(String, Json)>),
}

/// Lo que devuelve buscar algo que no está.
static NOTHING: Json = Json::Null;
/// Más anidamiento solo aparece en archivos maliciosos.
const MAX_DEPTH: usize = 100;

impl Json {
    pub fn parse(text: &str) -> Result<Json, String> {
        let mut p = Parser { text, at: 0 };
        let value = p.value(0)?;
        p.space();
        if p.at == text.len() { Ok(value) } else { Err(p.fail()) }
    }

    /// Miembro de un objeto, o `Null` si no lo hay.
    pub fn get(&self, name: &str) -> &Json {
        let Json::Object(members) = self else { return &NOTHING };
        members.iter().find(|(n, _)| n == name).map_or(&NOTHING, |(_, v)| v)
    }

    pub fn has(&self, name: &str) -> bool {
        *self.get(name) != Json::Null
    }

    pub fn list(&self) -> &[Json] {
        if let Json::List(items) = self { items } else { &[] }
    }

    pub fn text(&self) -> Option<&str> {
        if let Json::Text(text) = self { Some(text) } else { None }
    }

    /// Solo números finitos en `f32`.
    pub fn number(&self) -> Option<f32> {
        if let Json::Number(n) = self { Some(*n as f32).filter(|n| n.is_finite()) } else { None }
    }

    pub fn index(&self) -> Option<usize> {
        match self {
            Json::Number(n) if *n >= 0.0 && *n < 9e15 && n.fract() == 0.0 => Some(*n as usize),
            _ => None,
        }
    }

    /// `N` números seguidos.
    pub fn numbers<const N: usize>(&self) -> Option<[f32; N]> {
        let items: Vec<f32> = self.list().iter().filter_map(Json::number).collect();
        items.try_into().ok()
    }

    pub fn write(&self) -> String {
        let mut out = String::new();
        self.write_to(&mut out);
        out
    }

    fn write_to(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(b) => _ = write!(out, "{b}"),
            Json::Number(n) if n.is_finite() => _ = write!(out, "{n}"),
            Json::Number(_) => out.push('0'),
            Json::Text(text) => write_text(text, out),
            Json::List(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    item.write_to(out);
                }
                out.push(']');
            }
            Json::Object(members) => {
                out.push('{');
                for (i, (name, value)) in members.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_text(name, out);
                    out.push(':');
                    value.write_to(out);
                }
                out.push('}');
            }
        }
    }
}

fn write_text(text: &str, out: &mut String) {
    out.push('"');
    for c in text.chars() {
        match c {
            '"' | '\\' => out.extend(['\\', c]),
            c if c < ' ' => _ = write!(out, "\\u{:04x}", c as u32),
            c => out.push(c),
        }
    }
    out.push('"');
}

impl From<f32> for Json {
    fn from(n: f32) -> Json {
        // Con las cifras justas de un f32: 0.1 y no 0.10000000149.
        Json::Number(n.to_string().parse().unwrap_or(0.0))
    }
}
impl From<usize> for Json {
    fn from(n: usize) -> Json {
        Json::Number(n as f64)
    }
}
impl From<&str> for Json {
    fn from(text: &str) -> Json {
        Json::Text(text.into())
    }
}
impl From<Vec<Json>> for Json {
    fn from(items: Vec<Json>) -> Json {
        Json::List(items)
    }
}
impl<const N: usize> From<[f32; N]> for Json {
    fn from(items: [f32; N]) -> Json {
        Json::List(items.map(Json::from).into())
    }
}
impl From<Vec<(&str, Json)>> for Json {
    fn from(fields: Vec<(&str, Json)>) -> Json {
        Json::Object(fields.into_iter().map(|(name, value)| (name.to_string(), value)).collect())
    }
}

impl<const N: usize> From<[(&str, Json); N]> for Json {
    fn from(members: [(&str, Json); N]) -> Json {
        Json::Object(members.map(|(n, v)| (n.into(), v)).into())
    }
}

struct Parser<'a> {
    text: &'a str,
    at: usize,
}

impl Parser<'_> {
    fn fail(&self) -> String {
        format!("JSON no válido en el byte {}", self.at)
    }

    fn peek(&self) -> Option<u8> {
        self.text.as_bytes().get(self.at).copied()
    }

    fn space(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\r' | b'\n')) {
            self.at += 1;
        }
    }

    fn expect(&mut self, word: &str) -> Result<(), String> {
        if !self.text.as_bytes()[self.at..].starts_with(word.as_bytes()) {
            return Err(self.fail());
        }
        self.at += word.len();
        Ok(())
    }

    /// Tras un elemento: true si sigue otro y false si se ha cerrado la lista.
    fn more(&mut self, close: &str) -> Result<bool, String> {
        self.space();
        if self.peek() == Some(b',') {
            self.at += 1;
            return Ok(true);
        }
        self.expect(close).map(|()| false)
    }

    fn value(&mut self, depth: usize) -> Result<Json, String> {
        if depth > MAX_DEPTH {
            return Err("JSON con demasiados niveles".into());
        }
        self.space();
        match self.peek().ok_or_else(|| self.fail())? {
            b'n' => self.expect("null").map(|()| Json::Null),
            b't' => self.expect("true").map(|()| Json::Bool(true)),
            b'f' => self.expect("false").map(|()| Json::Bool(false)),
            b'"' => self.string().map(Json::Text),
            b'[' => {
                self.at += 1;
                self.space();
                let mut items = Vec::new();
                if self.peek() == Some(b']') {
                    self.at += 1;
                    return Ok(Json::List(items));
                }
                loop {
                    items.push(self.value(depth + 1)?);
                    if !self.more("]")? {
                        return Ok(Json::List(items));
                    }
                }
            }
            b'{' => {
                self.at += 1;
                self.space();
                let mut members = Vec::new();
                if self.peek() == Some(b'}') {
                    self.at += 1;
                    return Ok(Json::Object(members));
                }
                loop {
                    self.space();
                    let name = self.string()?;
                    self.space();
                    self.expect(":")?;
                    members.push((name, self.value(depth + 1)?));
                    if !self.more("}")? {
                        return Ok(Json::Object(members));
                    }
                }
            }
            _ => {
                let rest = &self.text.as_bytes()[self.at..];
                let digit = |b: &u8| matches!(b, b'0'..=b'9' | b'+' | b'-' | b'.' | b'e' | b'E');
                let length = rest.iter().take_while(|b| digit(b)).count();
                let number = self.text[self.at..self.at + length].parse();
                let number = number.map_err(|_| self.fail())?;
                self.at += length;
                Ok(Json::Number(number))
            }
        }
    }

    fn string(&mut self) -> Result<String, String> {
        self.expect("\"")?;
        let mut out = String::new();
        loop {
            let rest = &self.text[self.at..];
            let plain = rest.find(['"', '\\']).ok_or_else(|| self.fail())?;
            out.push_str(&rest[..plain]);
            self.at += plain + 1;
            if rest.as_bytes()[plain] == b'"' {
                return Ok(out);
            }
            let escape = self.peek().ok_or_else(|| self.fail())?;
            self.at += 1;
            out.push(match escape {
                b'"' | b'\\' | b'/' => escape as char,
                b'b' => '\u{8}',
                b'f' => '\u{c}',
                b'n' => '\n',
                b'r' => '\r',
                b't' => '\t',
                b'u' => {
                    let mut code = self.hex()?;
                    if (0xD800..0xDC00).contains(&code) && self.expect("\\u").is_ok() {
                        // Par suplente: un carácter en dos mitades.
                        let low = self.hex()?.wrapping_sub(0xDC00) & 0x3FF;
                        code = 0x10000 + ((code - 0xD800) << 10 | low);
                    }
                    char::from_u32(code).unwrap_or('\u{FFFD}')
                }
                _ => return Err(self.fail()),
            });
        }
    }

    fn hex(&mut self) -> Result<u32, String> {
        let digits = self.text.get(self.at..self.at + 4).ok_or_else(|| self.fail())?;
        let code = u32::from_str_radix(digits, 16).map_err(|_| self.fail())?;
        self.at += 4;
        Ok(code)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_and_escapes() {
        let text = r#" {"a" : [1, -2.5e1, true, null, "\u00f1\n\"\ud83d\ude00"], "b":{}, "c":[]} "#;
        let value = Json::parse(text).unwrap();
        assert_eq!(value.get("a").list()[4].text(), Some("ñ\n\"😀"));
        assert_eq!(value.get("a").list()[1].number(), Some(-25.0));
        assert_eq!((value.has("b"), value.has("z")), (true, false));
        assert_eq!(Json::parse(&value.write()).unwrap(), value);
        assert_eq!(Json::from([0.1, 2.0]).write(), "[0.1,2]");
    }

    #[test]
    fn malformed_text_is_an_error() {
        let deep = "[".repeat(100_000);
        for bad in ["", "{", "[1,]", "{\"a\"}", "tru", "1 2", "\"a", "\"\\u12\"", "\"\\uñ00\"", "-", &deep] {
            assert!(Json::parse(bad).is_err());
        }
        let good = r#"{"a":[1,"\u00f1ñ"],"b":true}"#;
        for (i, _) in good.char_indices() {
            assert!(Json::parse(&good[..i]).is_err());
        }
    }
}
