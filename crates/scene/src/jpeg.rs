//! Pruebas de la lectura de JPEG del núcleo, con un codificador propio.

use crate::Texture;

type Image = (usize, usize, Vec<u32>);

fn decode(data: &[u8]) -> Result<Image, String> {
    Ok(Texture::new("", data.to_vec())?.levels[0].clone())
}

/// Escribe un JPEG con códigos de Huffman triviales: cada símbolo es él
/// mismo en 9 bits.
#[derive(Default)]
struct Encoder {
    out: Vec<u8>,
    buffer: u32,
    count: u32,
}

// Los índices nombran canales y frecuencias.
#[allow(clippy::needless_range_loop)]
impl Encoder {
    fn put(&mut self, value: i32, n: u32) {
        for i in (0..n).rev() {
            self.buffer = self.buffer << 1 | (value >> i & 1) as u32;
            self.count += 1;
            if self.count == 8 {
                self.out.push(self.buffer as u8);
                if self.buffer as u8 == 0xFF {
                    self.out.push(0);
                }
                (self.buffer, self.count) = (0, 0);
            }
        }
    }
    fn flush(&mut self) {
        while self.count > 0 {
            self.put(1, 1);
        }
    }
    fn symbol(&mut self, run: u32, size: u32) {
        self.put((run << 4 | size) as i32, 9);
    }
    fn signed(&mut self, v: i32, size: u32) {
        self.put(if v < 0 { v + (1 << size) - 1 } else { v }, size);
    }
    fn segment(&mut self, marker: u8, body: &[u8]) {
        self.out.extend([0xFF, marker]);
        self.out.extend((body.len() as u16 + 2).to_be_bytes());
        self.out.extend(body);
    }
    fn start(&mut self, sof: u8, size: [u16; 2], restart: u16) {
        self.out.extend([0xFF, 0xD8]);
        self.segment(0xDB, &[&[0][..], &[3; 64]].concat());
        let [[w0, w1], [h0, h1]] = size.map(u16::to_be_bytes);
        // Color con el brillo a doble resolución.
        self.segment(sof, &[8, h0, h1, w0, w1, 3, 1, 0x22, 0, 2, 0x11, 0, 3, 0x11, 0]);
        let mut counts = [0; 16];
        counts[8] = 255;
        let symbols: Vec<u8> = (0..255).collect();
        self.segment(0xC4, &[&[0][..], &counts, &symbols, &[0x10], &counts, &symbols].concat());
        self.segment(0xDD, &restart.to_be_bytes());
    }
    fn scan(&mut self, ids: &[u8], first: u8, last: u8, high: u8, low: u8) {
        let mut body = vec![ids.len() as u8];
        ids.iter().for_each(|&id| body.extend([id, 0]));
        body.extend([first, last, high << 4 | low]);
        self.segment(0xDA, &body);
    }
    fn dc(&mut self, v: i32, last: &mut i32) {
        let d = v - std::mem::replace(last, v);
        let size = 32 - d.unsigned_abs().leading_zeros();
        self.symbol(0, size);
        self.signed(d, size);
    }
    /// Coeficientes en zigzag. `ends` acumula bloques terminados.
    fn ac(&mut self, b: &[i32; 64], first: usize, last: usize, low: u32, ends: &mut Option<u32>) {
        let mut run = 0;
        for &v in &b[first..=last] {
            let v = v.signum() * (v.abs() >> low);
            if v == 0 {
                run += 1;
                continue;
            }
            self.end_run(ends);
            while run > 15 {
                self.symbol(15, 0);
                run -= 16;
            }
            let size = 32 - v.unsigned_abs().leading_zeros();
            self.symbol(run, size);
            self.signed(v, size);
            run = 0;
        }
        if run > 0 {
            match ends {
                Some(n) => *n += 1,
                None => self.symbol(0, 0),
            }
        }
    }
    fn end_run(&mut self, ends: &mut Option<u32>) {
        if let Some(n) = ends.as_mut().filter(|n| **n > 0) {
            let size = 31 - n.leading_zeros();
            self.symbol(size, 0);
            self.put(*n as i32 - (1 << size), size);
            *n = 0;
        }
    }
    fn refine(&mut self, b: &[i32; 64], first: usize, last: usize, low: u32) {
        let level = |k: usize| b[k].abs() >> low;
        let newest = (first..=last).rev().find(|&k| level(k) == 1).unwrap_or(0);
        let (mut run, mut pending) = (0, Vec::new());
        for k in first..=last {
            match level(k) {
                0 => run += 1,
                a => {
                    while run > 15 && k <= newest {
                        self.symbol(15, 0);
                        pending.drain(..).for_each(|p| self.put(p, 1));
                        run -= 16;
                    }
                    if a > 1 {
                        pending.push(a & 1);
                        continue;
                    }
                    self.symbol(run, 1);
                    self.put((b[k] > 0) as i32, 1);
                    pending.drain(..).for_each(|p| self.put(p, 1));
                    run = 0;
                }
            }
        }
        if run > 0 || !pending.is_empty() {
            self.symbol(0, 0);
            pending.drain(..).for_each(|p| self.put(p, 1));
        }
    }
}

/// 40x24 en 4:2:0: 3x2 grupos, con 6x4 bloques de brillo y 3x2 de cada color.
/// La última columna de brillo es relleno.
fn blocks() -> [Vec<[i32; 64]>; 3] {
    let mut seed = 5u32;
    let mut random = |below: u32| {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 10) % below
    };
    [24, 6, 6].map(|count| {
        let block = |_| {
            let mut b = [0; 64];
            b[0] = random(200) as i32 - 100;
            // Algunos bloques quedan sin más frecuencias.
            if random(3) > 0 {
                for v in &mut b[1..] {
                    if random(6) == 0 {
                        *v = random(31) as i32 - 15;
                    }
                }
            }
            b
        };
        (0..count).map(block).collect()
    })
}

fn order(c: usize) -> Vec<usize> {
    // Orden por grupos de los bloques de un canal.
    (0..6)
        .flat_map(|u| {
            let (x, y) = (u % 3, u / 3);
            if c == 0 {
                let at = y * 2 * 6 + x * 2;
                vec![at, at + 1, at + 6, at + 7]
            } else {
                vec![u]
            }
        })
        .collect()
}

fn sequential(restart: u16) -> Vec<u8> {
    let all = blocks();
    let mut e = Encoder::default();
    e.start(0xC0, [40, 24], restart);
    e.scan(&[1, 2, 3], 0, 63, 0, 0);
    let mut last = [0; 3];
    for u in 0..6 {
        if restart > 0 && u > 0 && u % restart as usize == 0 {
            e.flush();
            e.out.extend([0xFF, 0xD0 + (u / restart as usize - 1) as u8 % 8]);
            last = [0; 3];
        }
        for c in 0..3 {
            let n = if c == 0 { 4 } else { 1 };
            for &i in &order(c)[u * n..(u + 1) * n] {
                e.dc(all[c][i][0], &mut last[c]);
                e.ac(&all[c][i], 1, 63, 0, &mut None);
            }
        }
    }
    e.flush();
    e.out.extend([0xFF, 0xD9]);
    e.out
}

#[allow(clippy::needless_range_loop)]
fn progressive() -> Vec<u8> {
    let all = blocks();
    let mut e = Encoder::default();
    e.start(0xC2, [40, 24], 0);
    e.scan(&[1, 2, 3], 0, 0, 0, 1);
    let mut last = [0; 3];
    let each = |e: &mut Encoder, f: &mut dyn FnMut(&mut Encoder, usize, &[i32; 64])| {
        for u in 0..6 {
            for c in 0..3 {
                let n = if c == 0 { 4 } else { 1 };
                order(c)[u * n..(u + 1) * n].iter().for_each(|&i| f(e, c, &all[c][i]));
            }
        }
        e.flush();
    };
    each(&mut e, &mut |e, c, b| e.dc(b[0] >> 1, &mut last[c]));
    for c in 0..3 {
        // Sin las columnas de relleno: 5x3 bloques de brillo, 3x2 de color.
        let own: Vec<&[i32; 64]> = (0..all[c].len())
            .filter(|i| c > 0 || (i % 6 < 5 && i / 6 < 3))
            .map(|i| &all[c][i])
            .collect();
        let id = [c as u8 + 1];
        for (first, last, low) in [(1, 5, 2), (6, 63, 2)] {
            e.scan(&id, first, last, 0, low);
            let mut ends = Some(0);
            for b in &own {
                e.ac(b, first as usize, last as usize, low as u32, &mut ends);
            }
            e.end_run(&mut ends);
            e.flush();
        }
        for low in [1, 0] {
            e.scan(&id, 1, 63, low + 1, low);
            own.iter().for_each(|b| e.refine(b, 1, 63, low as u32));
            e.flush();
        }
    }
    e.scan(&[1, 2, 3], 0, 0, 1, 0);
    each(&mut e, &mut |e, _, b| e.put(b[0] & 1, 1));
    e.out.extend([0xFF, 0xD9]);
    e.out
}

#[test]
fn sequential_restarts_and_progressive_give_the_same_image() {
    let plain = decode(&sequential(0)).unwrap();
    assert_eq!((plain.0, plain.1, plain.2.len()), (40, 24, 960));
    assert!(plain.2.iter().any(|p| *p != plain.2[0]));
    assert!(decode(&sequential(2)).unwrap() == plain);
    assert!(decode(&progressive()).unwrap() == plain);
}

#[test]
fn damage_never_panics() {
    for good in [sequential(2), progressive()] {
        for i in 0..good.len() {
            assert!(decode(&good[..i]).is_err(), "corte en {i}");
            let mut bad = good.clone();
            bad[i] ^= [0x01, 0x80, 0xFF][i % 3];
            let _ = decode(&bad);
        }
    }
}
