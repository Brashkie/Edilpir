//! Hacer sonar la mezcla de una animación.

#[cfg(windows)]
pub use native::Player;
#[cfg(not(windows))]
pub use piped::Player;

#[cfg(windows)]
mod native {
    use std::ffi::c_void;

    #[repr(C)]
    struct Format {
        tag: u16,
        channels: u16,
        rate: u32,
        bytes: u32,
        align: u16,
        bits: u16,
        extra: u16,
    }

    #[repr(C)]
    struct Header {
        data: *const c_void,
        length: u32,
        recorded: u32,
        user: usize,
        flags: u32,
        loops: u32,
        next: *mut c_void,
        reserved: usize,
    }

    #[link(name = "winmm")]
    unsafe extern "system" {
        fn waveOutOpen(out: *mut *mut c_void, device: u32, format: *const Format, call: usize, user: usize, flags: u32) -> u32;
        fn waveOutPrepareHeader(out: *mut c_void, header: *mut Header, size: u32) -> u32;
        fn waveOutUnprepareHeader(out: *mut c_void, header: *mut Header, size: u32) -> u32;
        fn waveOutWrite(out: *mut c_void, header: *mut Header, size: u32) -> u32;
        fn waveOutReset(out: *mut c_void) -> u32;
        fn waveOutClose(out: *mut c_void) -> u32;
    }

    const SIZE: u32 = size_of::<Header>() as u32;

    /// Un sonido que suena hasta que se acaba o se suelta.
    pub struct Player {
        out: *mut c_void,
        header: Box<Header>,
        /// Las lee el sistema mientras suena.
        _samples: Vec<[i16; 2]>,
    }

    impl Player {
        /// Hace sonar parejas de muestras. `None` si no hay por dónde.
        pub fn start(samples: Vec<[i16; 2]>, rate: u32) -> Option<Player> {
            let length = u32::try_from(size_of_val(&samples[..])).ok().filter(|&n| n > 0)?;
            let format = Format { tag: 1, channels: 2, rate, bytes: rate * 4, align: 4, bits: 16, extra: 0 };
            let mut out = std::ptr::null_mut();
            // SAFETY: el dispositivo por defecto, sin avisos.
            if unsafe { waveOutOpen(&mut out, u32::MAX, &format, 0, 0, 0) } != 0 {
                return None;
            }
            let data = samples.as_ptr().cast();
            let header =
                Header { data, length, recorded: 0, user: 0, flags: 0, loops: 0, next: std::ptr::null_mut(), reserved: 0 };
            let mut player = Player { out, header: Box::new(header), _samples: samples };
            // SAFETY: la cabecera y las muestras no se mueven ni se sueltan hasta que
            // `drop` ha parado el sonido.
            let fine = unsafe {
                waveOutPrepareHeader(out, &mut *player.header, SIZE) == 0 && waveOutWrite(out, &mut *player.header, SIZE) == 0
            };
            fine.then_some(player)
        }
    }

    impl Drop for Player {
        fn drop(&mut self) {
            // SAFETY: después de `waveOutReset` el sistema ya no usa nada nuestro.
            unsafe {
                waveOutReset(self.out);
                waveOutUnprepareHeader(self.out, &mut *self.header, SIZE);
                waveOutClose(self.out);
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::time::{Duration, Instant};

        /// El sistema recorre las muestras a su ritmo. Son silencio.
        #[test]
        fn samples_are_played_at_their_pace() {
            let start = Instant::now();
            // Donde no hay altavoces no hay nada que probar.
            let Some(player) = Player::start(vec![[0; 2]; 44_100 / 5], 44_100) else { return };
            // SAFETY: la cabecera está viva; la cambia el sistema, por eso se lee así.
            let done = || unsafe { std::ptr::read_volatile(&player.header.flags) } & 1 != 0;
            assert!(!done());
            while !done() {
                assert!(start.elapsed() < Duration::from_secs(10), "no avanza");
                std::thread::sleep(Duration::from_millis(5));
            }
            assert!(start.elapsed() > Duration::from_millis(150), "{:?}", start.elapsed());
            println!("ha sonado en {:?}", start.elapsed());
        }
    }
}

#[cfg(not(windows))]
mod piped {
    use std::io::Write;
    use std::process::{Child, Command, Stdio};

    /// Un sonido que suena hasta que se acaba o se suelta. Lo pone el programa del sistema:
    /// cada escritorio tiene su propio reparto del sonido, y él sabe cuál.
    pub struct Player(Child);

    impl Player {
        /// Hace sonar parejas de muestras. `None` si no hay por dónde.
        pub fn start(samples: Vec<[i16; 2]>, rate: u32) -> Option<Player> {
            let mut child = Command::new("aplay")
                .args(["-q", "-t", "raw", "-f", "S16_LE", "-c", "2", "-r", &rate.to_string(), "-"])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .ok()?;
            let mut pipe = child.stdin.take()?;
            // Si se corta antes de tiempo, la escritura falla y el hilo acaba.
            std::thread::spawn(move || {
                for part in samples.chunks(4096) {
                    let bytes: Vec<u8> = part.iter().flatten().flat_map(|s| s.to_le_bytes()).collect();
                    if pipe.write_all(&bytes).is_err() {
                        return;
                    }
                }
            });
            Some(Player(child))
        }
    }

    impl Drop for Player {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}
