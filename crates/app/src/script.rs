//! Los scripts de un juego: se traducen a código máquina con el compilador que haya en el
//! ordenador y se ejecutan en un programa aparte (`crates/app/scripts/motor.c`). Si uno
//! falla o no acaba nunca, se cierra ese programa y Edilpir sigue.

use edilpir_scene::{Scene, Tongue};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

const HEADER: &str = include_str!("../scripts/edilpir.h");
const BINDINGS: &str = include_str!("../scripts/edilpir.zig");
const MODULE: &str = include_str!("../scripts/edilpir.f90");
const MOTOR: &str = include_str!("../scripts/motor.c");
/// Lo que le falta al enlazador para las funciones propias de Fortran.
const SUPPORT: &str = include_str!("../scripts/apoyo.c");

/// Lo que se espera por una respuesta. El propio programa avisa antes, a los dos segundos.
const PATIENCE: Duration = Duration::from_secs(6);
/// Archivos que se guardan de otras veces.
const MOST_KEPT: usize = 600;
const MOST_NOTES: usize = 200;

/// Lo que ha ido mal, y dónde.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Fault {
    /// Cuál de los scripts, si se sabe.
    pub script: Option<usize>,
    /// Desde 1, o 0 si no se sabe.
    pub line: u32,
    pub text: String,
    /// El nombre del objeto en el que ha pasado.
    pub object: Option<String>,
}

impl Fault {
    fn plain(text: impl Into<String>) -> Vec<Fault> {
        vec![Fault { text: text.into(), ..Fault::default() }]
    }
}

pub type Source = (Tongue, String);

/// Los scripts distintos de una escena, en orden de aparición, y cuál es el de cada objeto.
pub fn collect(scene: &Scene) -> (Vec<Source>, Vec<Option<usize>>) {
    let mut all: Vec<Source> = Vec::new();
    let which = scene
        .objects
        .iter()
        .map(|o| {
            let (tongue, text) = o.script()?;
            Some(all.iter().position(|(t, s)| (*t, &**s) == (tongue, text)).unwrap_or_else(|| {
                all.push((tongue, text.to_owned()));
                all.len() - 1
            }))
        })
        .collect();
    (all, which)
}

/// Cambia el texto de los scripts por su número, que es lo único que hace falta para jugar:
/// quien reparte un juego no reparte su código.
pub fn seal(scene: &mut Scene) {
    let which = collect(scene).1;
    for (o, which) in scene.objects.iter_mut().zip(which) {
        if let Some(which) = which {
            let o = edilpir_scene::Shared::make_mut(o);
            o.set_script(Some((Tongue::C, &which.to_string())));
        }
    }
}

/// Saca a un archivo el programa de los scripts de un juego.
pub fn unpack(program: &[u8]) -> Result<PathBuf, String> {
    let folder = folder();
    fs::create_dir_all(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
    let bytes = program.iter().fold(0xCBF2_9CE4_8422_2325u64, |h, b| (h ^ *b as u64).wrapping_mul(0x100_0000_01B3));
    let path = folder.join(format!("juego{bytes:016x}{}", if cfg!(windows) { ".exe" } else { ".run" }));
    put(&path, program)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o700));
    }
    Ok(path)
}

/// FNV-1a, de Fowler, Noll y Vo.
pub fn mark(parts: &[&str]) -> u64 {
    let bytes = parts.iter().flat_map(|p| p.bytes().chain([0]));
    bytes.fold(0xCBF2_9CE4_8422_2325, |h, b| (h ^ b as u64).wrapping_mul(0x100_0000_01B3))
}

fn own_mark((tongue, text): &Source) -> u64 {
    mark(&[tongue.suffix(), text, HEADER, BINDINGS, MODULE])
}

/// El compilador: el que diga `EDILPIR_ZIG`, el del sistema o el de sus carpetas de siempre.
fn compiler() -> Result<PathBuf, String> {
    let name = if cfg!(windows) { "zig.exe" } else { "zig" };
    let mut places: Vec<PathBuf> = std::env::var_os("EDILPIR_ZIG").map(PathBuf::from).into_iter().collect();
    places.extend(std::env::var_os("PATH").iter().flat_map(std::env::split_paths).map(|p| p.join(name)));
    for root in ["ProgramFiles", "LOCALAPPDATA", "USERPROFILE", "HOME"].iter().filter_map(std::env::var_os) {
        places.extend(["Zig", "zig", ".zig", "Programs/Zig"].map(|p| Path::new(&root).join(p).join(name)));
    }
    places.extend(["/usr/local/zig/zig", "/opt/zig/zig", "/snap/bin/zig"].map(PathBuf::from));
    let found = places.into_iter().find(|p| p.is_file());
    found.ok_or_else(|| "Para ejecutar scripts hace falta Zig 0.14, que también compila C: descárgalo de ziglang.org y ponlo en el PATH".into())
}

/// El de Fortran: el que diga `EDILPIR_FORTRAN`, el del sistema o el de sus carpetas de siempre.
/// Tiene que ser de 64 bits, y en los ordenadores suele quedar alguno viejo de 32.
fn fortran() -> Result<PathBuf, String> {
    static FOUND: OnceLock<PathBuf> = OnceLock::new();
    if let Some(found) = FOUND.get() {
        return Ok(found.clone());
    }
    let name = if cfg!(windows) { "gfortran.exe" } else { "gfortran" };
    let mut places: Vec<PathBuf> = std::env::var_os("EDILPIR_FORTRAN").map(PathBuf::from).into_iter().collect();
    if cfg!(windows) {
        for root in ["C:/msys64", "C:/tools/msys64"] {
            places.extend(["ucrt64", "mingw64"].map(|p| Path::new(root).join(p).join("bin").join(name)));
        }
        places.extend(["C:/w64devkit/bin", "C:/mingw64/bin"].map(|p| Path::new(p).join(name)));
        places.extend(std::env::var_os("USERPROFILE").map(|home| Path::new(&home).join("scoop/apps/gcc/current/bin").join(name)));
    }
    places.extend(std::env::var_os("PATH").iter().flat_map(std::env::split_paths).map(|p| p.join(name)));
    let fits = |p: &PathBuf| p.is_file() && ask(p, "-dumpmachine").is_some_and(|m| m.starts_with("x86_64") || m.starts_with("aarch64"));
    let found = places.into_iter().find(fits);
    let found = found.ok_or("Para los scripts en Fortran hace falta gfortran de 64 bits: en Windows, el paquete mingw-w64-ucrt-x86_64-gcc-fortran de MSYS2")?;
    Ok(FOUND.get_or_init(|| found).clone())
}

/// Lo que contesta un compilador a una pregunta.
fn ask(program: &Path, question: &str) -> Option<String> {
    let done = quiet(program).arg(question).stdin(Stdio::null()).output().ok()?;
    done.status.success().then(|| String::from_utf8_lossy(&done.stdout).trim().to_owned())
}

/// Si hay con qué compilar.
#[cfg(test)]
pub fn is_ready() -> bool {
    compiler().is_ok()
}

fn quiet(program: &Path) -> Command {
    #[allow(unused_mut)]
    let mut command = Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // Sin ventana de consola.
        command.creation_flags(0x0800_0000);
    }
    // Un compilador que no está en el PATH no encuentra sus propias piezas.
    if let Some(own) = program.parent().filter(|p| !p.as_os_str().is_empty()) {
        let rest = std::env::var_os("PATH").unwrap_or_default();
        if let Ok(path) = std::env::join_paths(std::iter::once(own.to_path_buf()).chain(std::env::split_paths(&rest))) {
            command.env("PATH", path);
        }
    }
    command
}

/// Donde se guarda lo compilado, para no repetirlo.
fn folder() -> PathBuf {
    std::env::temp_dir().join("edilpir-scripts")
}

/// Escribe un archivo si no está ya igual. Nadie lo ve a medias.
fn put(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if fs::read(path).is_ok_and(|old| old == bytes) {
        return Ok(());
    }
    let own = path.with_extension(format!("{}-{:?}.tmp", std::process::id(), std::thread::current().id()).replace(['(', ')'], ""));
    let run = || {
        fs::write(&own, bytes)?;
        fs::rename(&own, path)
    };
    run().map_err(|e| {
        let _ = fs::remove_file(&own);
        format!("{}: {e}", path.display())
    })
}

/// El objeto de un script, o lo que tiene mal.
type Compiled = Result<String, Vec<Fault>>;

struct Shop {
    zig: PathBuf,
    folder: PathBuf,
    /// Con todas las comprobaciones, o para que corra lo más posible.
    safe: bool,
}

impl Shop {
    /// Llama al compilador para hacer `out`, si no estaba hecho.
    fn make(&self, out: &str, args: &[&str]) -> Result<(), String> {
        let path = self.folder.join(out);
        if path.is_file() {
            return Ok(());
        }
        // Dos a la vez no se pisan: cada uno hace el suyo y lo pone en su sitio al acabar.
        let suffix = path.extension().map_or(String::new(), |e| format!(".{}", e.to_string_lossy()));
        let part = format!("a{}-{:x}{suffix}", std::process::id(), mark(&[out, &format!("{:?}", std::thread::current().id())]));
        // Los de Fortran empiezan por lo que se le pide; los de Zig, por la orden.
        let program = if args[0].starts_with('-') { &fortran()? } else { &self.zig };
        let into = if args[0] == "build-obj" { format!("-femit-bin={part}") } else { format!("-o{part}") };
        let mut command = quiet(program);
        command.args(args).arg(into).current_dir(&self.folder).env("ZIG_LOCAL_CACHE_DIR", self.folder.join("cache"));
        let done = command.stdin(Stdio::null()).output().map_err(|e| format!("{}: {e}", program.display()))?;
        let part = self.folder.join(part);
        if done.status.success() && part.is_file() {
            return fs::rename(&part, &path).or_else(|e| if path.is_file() { Ok(()) } else { Err(e.to_string()) });
        }
        let _ = fs::remove_file(part);
        Err(String::from_utf8_lossy(&done.stderr).into_owned())
    }

    /// El módulo `edilpir` de Fortran, hecho con el compilador que hay: la carpeta en la que
    /// está y su objeto.
    fn module(&self) -> Result<String, String> {
        static ONE: Mutex<()> = Mutex::new(());
        let _one = ONE.lock().unwrap_or_else(PoisonError::into_inner);
        let compiler = fortran()?;
        let name = format!("f{:016x}", mark(&[MODULE, &compiler.to_string_lossy(), &ask(&compiler, "-dumpversion").unwrap_or_default()]));
        let place = self.folder.join(&name);
        if !place.join("edilpir.mod").is_file() {
            // Entera de una vez, por si otro Edilpir la hace también.
            let own = format!("{name}-{}", std::process::id());
            fs::create_dir_all(self.folder.join(&own)).map_err(|e| e.to_string())?;
            self.make(&format!("{own}/edilpir.o"), &["-c", "-O2", "-J", &own, "edilpir.f90"])?;
            if fs::rename(self.folder.join(&own), &place).is_err() {
                let _ = fs::remove_dir_all(self.folder.join(&own));
            }
        }
        Ok(name)
    }

    fn mode(&self) -> &'static str {
        if self.safe { "s" } else { "r" }
    }

    /// El objeto de un script.
    fn compile(&self, source: &Source) -> Result<String, String> {
        let id = format!("g{:016x}", own_mark(source));
        let (tongue, text) = source;
        let file = format!("{id}.{}", tongue.suffix());
        put(&self.folder.join(&file), text.as_bytes())?;
        let out = format!("{id}{}.o", self.mode());
        let names = ["al_empezar", "al_actualizar", "al_tocar"].map(|n| format!("-D{n}={id}_{n}"));
        if *tongue == Tongue::Zig {
            // Exporta las que haya con su propio nombre.
            let mut wrapper = format!(
                "const std = @import(\"std\");\nconst g = @import(\"{file}\");\n\
                 fn hecho(r: anytype) void {{ if (@typeInfo(@TypeOf(r)) == .error_union) {{ r catch |x| std.debug.panic(\"error.{{s}}\", .{{@errorName(x)}}); }} }}\n"
            );
            for (name, takes, gives) in [("al_empezar", "a: c_uint", "a"), ("al_actualizar", "a: c_uint, b: f32", "a, b"), ("al_tocar", "a: c_uint, b: c_uint", "a, b")] {
                wrapper += &format!(
                    "fn {name}({takes}) callconv(.c) void {{ hecho(g.{name}({gives})); }}\n\
                     comptime {{ if (@hasDecl(g, \"{name}\")) @export(&{name}, .{{ .name = \"{id}_{name}\" }}); }}\n"
                );
            }
            let root = format!("{id}-raiz.zig");
            put(&self.folder.join(&root), wrapper.as_bytes())?;
            self.make(&out, &["build-obj", &root, "-lc", if self.safe { "-ODebug" } else { "-OReleaseFast" }])?;
            return Ok(out);
        }
        if *tongue == Tongue::Fortran {
            let module = format!("-I{}", self.module()?);
            // Mayúsculas y minúsculas son lo mismo, pero no para quien cambia los nombres.
            let loud = ["al_empezar", "al_actualizar", "al_tocar"].map(|n| format!("-D{}={id}_{n}", n.to_uppercase()));
            let mut args = vec!["-c", "-cpp", &module, &file, "-fimplicit-none", "-fno-underscoring", "-fdiagnostics-plain-output"];
            args.extend(["-ffree-line-length-none", "-Wimplicit-interface", "-Werror=implicit-interface"]);
            args.extend(names.iter().chain(&loud).map(|n| &**n));
            args.extend(if self.safe { &["-O1", "-g", "-fcheck=all,no-recursion,no-array-temps"][..] } else { &["-O3"] });
            self.make(&out, &args)?;
            return Ok(out);
        }
        let mut args = vec!["cc", "-c", "-I.", &file, &names[0], &names[1], &names[2]];
        if *tongue == Tongue::C {
            args.extend(["-std=gnu17", "-Werror=implicit-function-declaration", "-Werror=return-type", "-Wno-parentheses"]);
            args.extend(if self.safe { &["-O1", "-g", "-fsanitize=undefined", "-fno-sanitize-trap=undefined"][..] } else { &["-O2", "-fno-sanitize=undefined"] });
        }
        self.make(&out, &args)?;
        Ok(out)
    }
}

impl Shop {
    /// Lo que hay que enlazar además, si hay algún script en Fortran: va dentro del programa,
    /// y quien juega no tiene que instalar nada.
    fn fortran_pieces(&self) -> Result<Vec<String>, String> {
        let module = self.module()?;
        let support = format!("apoyo{:016x}.o", mark(&[SUPPORT]));
        self.make(&support, &["cc", "-c", "-O2", "-w", "apoyo.c"])?;
        let compiler = fortran()?;
        let mut all = vec![format!("{module}/edilpir.o"), support];
        // Las que el compilador no tiene las contesta sin carpeta.
        let own = ["libgfortran.a", "libquadmath.a", "libgcc.a"].map(|name| ask(&compiler, &format!("-print-file-name={name}")));
        all.extend(own.into_iter().flatten().filter(|p| Path::new(p).is_absolute()));
        if all.len() == 2 {
            return Err("Al compilador de Fortran le falta libgfortran.a".into());
        }
        Ok(all)
    }
}

/// Prepara la carpeta, y quita lo más viejo si hay demasiado.
fn open(safe: bool) -> Result<Shop, String> {
    let (zig, folder) = (compiler()?, folder());
    fs::create_dir_all(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
    let mut old: Vec<_> = fs::read_dir(&folder)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.metadata().ok().filter(|m| m.is_file()).and_then(|m| Some((m.modified().ok()?, e.path()))))
        .collect();
    if old.len() > MOST_KEPT {
        old.sort();
        old.iter().take(old.len() - MOST_KEPT / 2).for_each(|(_, path)| _ = fs::remove_file(path));
    }
    put(&folder.join("edilpir.h"), HEADER.as_bytes())?;
    put(&folder.join("edilpir.zig"), BINDINGS.as_bytes())?;
    put(&folder.join("edilpir.f90"), MODULE.as_bytes())?;
    put(&folder.join("motor.c"), MOTOR.as_bytes())?;
    put(&folder.join("apoyo.c"), SUPPORT.as_bytes())?;
    // El de las comprobaciones, que en Windows se pide aunque aquí no haga falta.
    put(&folder.join("liblibclang_rt.ubsan_standalone.a"), b"!<arch>\n")?;
    Ok(Shop { zig, folder, safe })
}

/// Mira si un script está bien escrito.
pub fn check(source: &Source) -> Result<(), Vec<Fault>> {
    let shop = open(true).map_err(Fault::plain)?;
    shop.compile(source).map(|_| ()).map_err(|text| complaints(&text, std::slice::from_ref(source)))
}

/// El programa que ejecuta unos scripts.
pub fn build(sources: &[Source], safe: bool) -> Result<PathBuf, Vec<Fault>> {
    let shop = open(safe).map_err(Fault::plain)?;
    let whole: Vec<String> = sources.iter().map(|s| format!("{:016x}", own_mark(s))).collect();
    let name = format!("j{:016x}{}{}", mark(&[&whole.concat(), MOTOR]), shop.mode(), if cfg!(windows) { ".exe" } else { ".run" });
    let program = shop.folder.join(&name);
    if program.is_file() {
        return Ok(program);
    }
    // La tabla: lo que un script no escribe no hace nada.
    let mut table = String::from("struct G { void (*a)(unsigned); void (*b)(unsigned, float); void (*c)(unsigned, unsigned); };\n");
    for (id, (tongue, _)) in whole.iter().zip(sources) {
        // Fortran recibe dónde está cada valor, y no el valor.
        if *tongue == Tongue::Fortran {
            table += &format!(
                "__attribute__((weak)) void g{id}_al_empezar(const unsigned *y) {{}}\n\
                 __attribute__((weak)) void g{id}_al_actualizar(const unsigned *y, const float *s) {{}}\n\
                 __attribute__((weak)) void g{id}_al_tocar(const unsigned *y, const unsigned *q) {{}}\n\
                 static void s{id}_al_empezar(unsigned y) {{ g{id}_al_empezar(&y); }}\n\
                 static void s{id}_al_actualizar(unsigned y, float s) {{ g{id}_al_actualizar(&y, &s); }}\n\
                 static void s{id}_al_tocar(unsigned y, unsigned q) {{ g{id}_al_tocar(&y, &q); }}\n"
            );
            continue;
        }
        table += &format!(
            "__attribute__((weak)) void g{id}_al_empezar(unsigned y) {{}}\n__attribute__((weak)) void g{id}_al_actualizar(unsigned y, float s) {{}}\n\
             __attribute__((weak)) void g{id}_al_tocar(unsigned y, unsigned q) {{}}\n"
        );
    }
    table += "const struct G edilpir_guiones[] = {\n";
    for (id, (tongue, _)) in whole.iter().zip(sources) {
        let own = if *tongue == Tongue::Fortran { 's' } else { 'g' };
        table += &format!("{{ {own}{id}_al_empezar, {own}{id}_al_actualizar, {own}{id}_al_tocar }},\n");
    }
    table += "};\nint edilpir_motor(void);\nint main(void) { return edilpir_motor(); }\n";
    let table_name = format!("t{:016x}", mark(&[&table]));
    put(&shop.folder.join(format!("{table_name}.c")), table.as_bytes()).map_err(Fault::plain)?;

    // Cada uno por su cuenta, sin ocupar el ordenador entero.
    let motor = format!("motor{:016x}.o", mark(&[MOTOR, HEADER]));
    let next = Mutex::new(0);
    let objects: Mutex<Vec<(usize, Compiled)>> = Mutex::default();
    let work = || loop {
        let i = {
            let mut next = next.lock().unwrap_or_else(PoisonError::into_inner);
            *next += 1;
            *next - 1
        };
        let done = match i {
            0 => shop.make(&motor, &["cc", "-c", "-O2", "-fno-sanitize=undefined", "motor.c"]).map(|()| motor.clone()).map_err(Fault::plain),
            1 => {
                let out = format!("{table_name}.o");
                shop.make(&out, &["cc", "-c", "-O1", "-w", &format!("{table_name}.c")]).map(|()| out).map_err(Fault::plain)
            }
            _ if i - 2 < sources.len() => shop.compile(&sources[i - 2]).map_err(|text| complaints(&text, sources)),
            _ => return,
        };
        objects.lock().unwrap_or_else(PoisonError::into_inner).push((i, done));
    };
    let threads = std::thread::available_parallelism().map_or(2, |n| n.get().div_ceil(2)).min(sources.len() + 2);
    std::thread::scope(|s| (0..threads).for_each(|_| _ = s.spawn(work)));
    let mut objects = objects.into_inner().unwrap_or_else(PoisonError::into_inner);
    objects.sort_by_key(|o| o.0);
    let (mut args, mut faults) = (vec!["cc".to_owned(), "-L.".into()], Vec::new());
    for (_, done) in objects {
        match done {
            Ok(object) => args.push(object),
            Err(more) => faults.extend(more),
        }
    }
    if !faults.is_empty() {
        faults.dedup();
        return Err(faults);
    }
    if sources.iter().any(|s| s.0 == Tongue::Fortran) {
        args.extend(shop.fortran_pieces().map_err(Fault::plain)?);
    }
    args.extend(if safe { ["-g", "-lm"] } else { ["-s", "-lm"] }.map(String::from));
    let args: Vec<&str> = args.iter().map(|a| &**a).collect();
    shop.make(&name, &args).map_err(|text| complaints(&text, sources))?;
    Ok(program)
}

/// Lo que dicen los compiladores, en español lo que sale más a menudo. Lo que va entre
/// comillas se conserva.
fn plainly(text: &str) -> String {
    const KNOWN: &[(&str, &str)] = &[
        ("use of undeclared identifier '", "no se conoce «"),
        ("undeclared identifier '", "no se conoce «"),
        ("call to undeclared function '", "no hay ninguna función que se llame «"),
        ("expected ';'", "falta un «;» al final"),
        ("expected '}'", "falta cerrar una llave"),
        ("expected ')'", "falta cerrar un paréntesis"),
        ("expected expression", "aquí falta un valor"),
        ("too few arguments to function call", "le faltan valores a la función"),
        ("too many arguments to function call", "le sobran valores a la función"),
        ("unused variable", "una variable que no se usa"),
        ("unused local variable", "una variable que no se usa: quítala o escribe _ = nombre;"),
        ("unused local constant", "una constante que no se usa: quítala o escribe _ = nombre;"),
        ("unused function parameter", "un valor que no se usa: escribe _ = nombre;"),
        ("local variable is never mutated", "no cambia nunca: escribe const en vez de var"),
        ("non-void function does not return a value", "la función debe devolver algo"),
        ("unterminated", "hay unas comillas sin cerrar"),
        ("index out of bounds", "se sale de la lista"),
        ("integer overflow", "el número no cabe en un entero"),
        ("division by zero", "una división entre cero"),
        ("attempt to use null value", "usa algo que no hay"),
        ("reached unreachable code", "ha llegado a donde no debía"),
        ("integer cast truncated bits", "el número no cabe en ese tipo"),
        ("undefined symbol: ", "no hay ninguna función que se llame "),
        ("called with an implicit interface", "no hay ninguna función que se llame «"),
        ("has no IMPLICIT type", "no se conoce «"),
        ("passed INTEGER(4) to REAL(4)", "aquí va un número con punto: 1.0 en vez de 1"),
        ("passed REAL(4) to INTEGER(4)", "aquí va un objeto o un número sin punto"),
        ("Missing actual argument", "le faltan valores a la función"),
        ("More actual than formal arguments", "le sobran valores a la función"),
        ("Unterminated character constant", "hay unas comillas sin cerrar"),
        ("Expecting END IF", "falta cerrar un if: end if"),
        ("Expecting END DO", "falta cerrar un do: end do"),
        ("Expecting END SUBROUTINE", "falta cerrar la función: end subroutine"),
        ("Cannot assign to", "no se puede cambiar: es un valor que llega de fuera o una constante"),
        ("INTENT(IN)", "no se puede cambiar: es un valor que llega de fuera"),
        ("Unclassifiable statement", "no se entiende esta línea"),
        ("Syntax error", "no se entiende esta línea"),
        ("upper bound", "se sale de la lista"),
        ("lower bound", "se sale de la lista"),
        ("Recursive call to nonrecursive", "se llama a sí mismo"),
    ];
    let Some((from, to)) = KNOWN.iter().find(|(from, _)| text.contains(from)) else { return text.to_owned() };
    // El nombre del que habla.
    if let Some(name) = from.ends_with('\'').then(|| text.split(from).nth(1).and_then(|t| t.split('\'').next())).flatten() {
        return format!("{to}{name}»");
    }
    // Fortran lo pone delante, y entre comillas.
    if to.ends_with('«') {
        return format!("{to}{}»", text.split('\'').nth(1).unwrap_or("?"));
    }
    if from.ends_with(": ") {
        return format!("{to}{}", text.split(from).nth(1).unwrap_or_default());
    }
    (*to).to_owned()
}

/// Busca en una línea el archivo de uno de los scripts, y da cuál es, la línea y lo de detrás.
fn spot<'a>(line: &'a str, sources: &[Source]) -> Option<(usize, u32, &'a str)> {
    sources.iter().enumerate().find_map(|(i, s)| {
        let file = format!("g{:016x}.{}:", own_mark(s), s.0.suffix());
        let rest = &line[line.find(&file)? + file.len()..];
        let (number, rest) = rest.split_once(':').unwrap_or((rest, ""));
        Some((i, number.trim().parse().ok()?, rest))
    })
}

/// Los errores de un compilador.
fn complaints(text: &str, sources: &[Source]) -> Vec<Fault> {
    let mut faults: Vec<Fault> = Vec::new();
    for line in text.lines() {
        let Some((_, what)) = line.split_once("error: ").or_else(|| line.split_once("Error: ")) else { continue };
        let fault = match spot(line, sources) {
            Some((script, line, _)) => Fault { script: Some(script), line, text: plainly(what), object: None },
            None if what.contains("generated") || what.contains("warnings being treated") => continue,
            None => Fault { script: (sources.len() == 1).then_some(0), text: plainly(what), ..Fault::default() },
        };
        if faults.len() < 20 && !faults.contains(&fault) {
            faults.push(fault);
        }
    }
    // Los del propio script son los que ayudan.
    if faults.iter().any(|f| f.line > 0) {
        faults.retain(|f| f.line > 0);
    }
    if faults.is_empty() {
        let last = text.lines().map(str::trim).rfind(|l| !l.is_empty()).unwrap_or("no se ha podido compilar");
        faults = Fault::plain(last);
    }
    faults
}

// ---------------------------------------------------------------- el programa

/// Cómo está un objeto. Coincide con `Visto` en `motor.c`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Seen {
    pub id: u32,
    /// 1 si está oculto.
    pub flags: u32,
    pub pose: [f32; 9],
    pub low: [f32; 3],
    pub high: [f32; 3],
}

/// Quién es cada uno.
pub struct Named {
    pub id: u32,
    pub script: Option<usize>,
    pub name: String,
}

/// Lo que se le cuenta en cada imagen.
#[derive(Default)]
pub struct Moment {
    /// Los que han aparecido sin que los scripts lo sepan.
    pub fresh: Vec<Named>,
    pub seconds: f32,
    pub time: f32,
    /// Número que tendrá la próxima copia.
    pub next: u32,
    /// Número de quien juega.
    pub player: u32,
    pub grounded: bool,
    pub turned: [f32; 2],
    pub points: f32,
    pub keys: Vec<u32>,
    /// Los que han cambiado.
    pub seen: Vec<Seen>,
    /// A los que ha empezado a tocar.
    pub touched: Vec<u32>,
}

/// Lo que pide un script. El orden es el de `motor.c`.
#[derive(Clone, Debug, PartialEq)]
pub enum Ask {
    Place(u32, [f32; 9]),
    /// Lo mismo, pero poco a poco: dónde queda, y cuánto se ha movido y girado.
    Lead(u32, [f32; 9], [f32; 6]),
    Show(u32, bool),
    Paint(u32, [f32; 3]),
    Glow(u32, f32),
    Copy(u32, u32),
    Remove(u32),
    Jump(f32),
    Push(u32, [f32; 3]),
    Points(f32),
    Win,
    Lose,
    Beep(f32, f32),
    Say(String),
    Note(String),
}

enum Reply {
    Ask(Ask),
    /// Si se puede ir de un sitio a otro sin chocar.
    Clear([f32; 3], [f32; 3]),
    End,
}

fn listen(from: &mut impl Read) -> std::io::Result<Reply> {
    fn words<const N: usize>(from: &mut impl Read) -> std::io::Result<[u32; N]> {
        let mut bytes = [[0; 4]; N];
        from.read_exact(bytes.as_flattened_mut())?;
        Ok(bytes.map(u32::from_le_bytes))
    }
    fn numbers<const N: usize>(from: &mut impl Read) -> std::io::Result<[f32; N]> {
        // Un número imposible no debe llegar a la escena.
        Ok(words::<N>(from)?.map(f32::from_bits).map(|v| if v.is_finite() { v } else { 0.0 }))
    }
    fn text(from: &mut impl Read) -> std::io::Result<String> {
        let [size] = words(from)?;
        let mut bytes = vec![0; size.min(1024) as usize];
        from.read_exact(&mut bytes)?;
        Ok(String::from_utf8_lossy(&bytes).trim_end_matches('\u{FFFD}').to_owned())
    }
    let [what] = words(from)?;
    let ask = match what {
        0 => return Ok(Reply::End),
        1 => Ask::Place(words::<1>(from)?[0], numbers(from)?),
        2 => {
            let [id, on] = words(from)?;
            Ask::Show(id, on != 0)
        }
        3 => Ask::Paint(words::<1>(from)?[0], numbers(from)?),
        4 => Ask::Glow(words::<1>(from)?[0], numbers::<1>(from)?[0]),
        5 => {
            let [of, id] = words(from)?;
            Ask::Copy(of, id)
        }
        6 => Ask::Remove(words::<1>(from)?[0]),
        7 => Ask::Jump(numbers::<1>(from)?[0]),
        8 => Ask::Push(words::<1>(from)?[0], numbers(from)?),
        9 => Ask::Points(numbers::<1>(from)?[0]),
        10 => Ask::Win,
        11 => Ask::Lose,
        12 => {
            let [hertz, seconds] = numbers(from)?;
            Ask::Beep(hertz, seconds)
        }
        13 => Ask::Say(text(from)?),
        14 => Ask::Note(text(from)?),
        15 => return Ok(Reply::Clear(numbers(from)?, numbers(from)?)),
        16 => Ask::Lead(words::<1>(from)?[0], numbers(from)?, numbers(from)?),
        _ => return Err(std::io::ErrorKind::InvalidData.into()),
    };
    Ok(Reply::Ask(ask))
}

/// El programa de los scripts en marcha.
pub struct Host {
    child: Child,
    to: ChildStdin,
    from: Receiver<Vec<Reply>>,
    words: Arc<Mutex<Vec<String>>>,
    reader: Option<std::thread::JoinHandle<()>>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn give(out: &mut Vec<u8>, words: &[u32]) {
    words.iter().for_each(|w| out.extend(w.to_le_bytes()));
}

fn introduce(out: &mut Vec<u8>, objects: &[Named]) {
    give(out, &[objects.len() as u32]);
    for o in objects {
        give(out, &[o.id, o.script.map_or(u32::MAX, |s| s as u32), o.name.len() as u32]);
        out.extend(o.name.bytes());
    }
}

impl Host {
    pub fn start(program: &Path, objects: &[Named]) -> Result<Host, String> {
        let mut command = quiet(program);
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
        // Lo que escriba Fortran se ve en el acto.
        command.env("GFORTRAN_UNBUFFERED_ALL", "1");
        let mut child = command.spawn().map_err(|e| format!("No se pueden ejecutar los scripts: {e}"))?;
        let (Some(to), Some(output), Some(errors)) = (child.stdin.take(), child.stdout.take(), child.stderr.take()) else {
            return Err("No se pueden ejecutar los scripts".into());
        };
        let (send, from) = channel();
        let listener = move || {
            let mut output = BufReader::new(output);
            let mut all = Vec::new();
            while let Ok(reply) = listen(&mut output) {
                let ends = !matches!(reply, Reply::Ask(_));
                all.push(reply);
                // Uno que pide sin parar no debe llenar la memoria.
                if (ends || all.len() > 100_000) && send.send(std::mem::take(&mut all)).is_err() {
                    return;
                }
            }
        };
        let words = Arc::new(Mutex::new(Vec::new()));
        let own = words.clone();
        let reader = move || {
            let mut errors = BufReader::new(errors);
            let mut line = Vec::new();
            loop {
                line.clear();
                match (&mut errors).take(4096).read_until(b'\n', &mut line) {
                    Ok(1..) => {}
                    _ => return,
                }
                let mut all = own.lock().unwrap_or_else(PoisonError::into_inner);
                if all.len() < MOST_NOTES {
                    all.push(String::from_utf8_lossy(&line).trim_end().to_owned());
                }
            }
        };
        let spawn = |name: &str, f: Box<dyn FnOnce() + Send>| std::thread::Builder::new().name(name.into()).spawn(f).map_err(|e| e.to_string());
        spawn("scripts", Box::new(listener))?;
        let reader = Some(spawn("avisos", Box::new(reader))?);
        let mut host = Host { child, to, from, words, reader };
        let mut out = Vec::new();
        introduce(&mut out, objects);
        host.to.write_all(&out).map_err(|e| format!("Los scripts no responden: {e}"))?;
        Ok(host)
    }

    /// Pasa una imagen. `clear` dice si se puede ir de un sitio a otro.
    pub fn step(&mut self, moment: &Moment, mut clear: impl FnMut([f32; 3], [f32; 3]) -> bool, sources: &[Source]) -> Result<Vec<Ask>, Fault> {
        let mut out = Vec::with_capacity(moment.seen.len() * 68 + 256);
        let m = moment;
        give(&mut out, &[m.seconds.to_bits()]);
        introduce(&mut out, &m.fresh);
        give(&mut out, &[m.time.to_bits(), m.next, m.player + 1, m.grounded as u32]);
        give(&mut out, &[m.turned[0].to_bits(), m.turned[1].to_bits(), m.points.to_bits(), m.keys.len() as u32]);
        give(&mut out, &m.keys);
        give(&mut out, &[m.seen.len() as u32]);
        for s in &m.seen {
            give(&mut out, &[s.id, s.flags]);
            give(&mut out, &s.pose.map(f32::to_bits));
            give(&mut out, &s.low.map(f32::to_bits));
            give(&mut out, &s.high.map(f32::to_bits));
        }
        give(&mut out, &[m.touched.len() as u32]);
        give(&mut out, &m.touched);
        let mut asked = Vec::new();
        if self.to.write_all(&out).is_err() {
            return Err(self.fault(sources));
        }
        loop {
            let Ok(all) = self.from.recv_timeout(PATIENCE) else { return Err(self.fault(sources)) };
            for reply in all {
                match reply {
                    Reply::Ask(ask) => asked.push(ask),
                    Reply::End => return Ok(asked),
                    Reply::Clear(from, to) => {
                        if self.to.write_all(&(clear(from, to) as u32).to_le_bytes()).is_err() {
                            return Err(self.fault(sources));
                        }
                    }
                }
            }
        }
    }

    /// Lo que han escrito por su cuenta desde la última vez.
    pub fn notes(&mut self) -> Vec<String> {
        std::mem::take(&mut *self.words.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Por qué se ha cerrado.
    fn fault(&mut self, sources: &[Source]) -> Fault {
        // Si sigue vivo, es que no contesta.
        let mut code = None;
        for _ in 0..50 {
            code = self.child.try_wait().ok().flatten();
            if code.is_some() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
        let words = self.notes();
        let mut fault = Fault::default();
        for line in &words {
            // Así lo cuenta Fortran, en tres veces.
            if let Some((number, file)) = line.strip_prefix("At line ").and_then(|l| l.split_once(" of file ")) {
                let place = format!("{file}:{number}:");
                (fault.script, fault.line) = spot(&place, sources).map_or((None, 0), |(script, line, _)| (Some(script), line));
            } else if let Some(said) = line.strip_prefix("Fortran runtime error: ") {
                fault.text = plainly(said);
            } else if let Some((_, name)) = line.strip_prefix("EN ").and_then(|l| l.split_once('«')) {
                fault.object = Some(name.trim_end_matches('»').to_owned());
            }
            if let Some(said) = line.strip_prefix("FALLO ") {
                // «archivo:línea: qué ha pasado (en función de «objeto»)»
                let place = spot(said, sources);
                fault.object = said.rsplit_once('«').and_then(|(_, o)| o.split('»').next()).map(str::to_owned);
                fault.text = said.split_once(": ").map_or(said, |(_, t)| t).to_owned();
                (fault.script, fault.line) = place.map_or((None, 0), |(script, line, _)| (Some(script), line));
                return fault;
            }
            // Así lo cuenta Zig.
            if let Some((_, said)) = line.split_once("panic: ") {
                fault.text = plainly(said);
            }
            if !fault.text.is_empty()
                && fault.line == 0
                && let Some((script, line, _)) = spot(line, sources)
            {
                (fault.script, fault.line) = (Some(script), line);
            }
        }
        if fault.text.is_empty() {
            // Sin sitio donde apuntar cada llamada no puede decir ni eso.
            let deep = code.is_some_and(|c| c.code() == Some(0xC000_00FDu32 as i32));
            let why = if deep { "se llama a sí mismo sin parar" } else if code.is_none() { "no acaba nunca" } else { "se ha cerrado de golpe" };
            fault.text = why.into();
        }
        fault
    }
}

type Example = (&'static str, &'static [(Tongue, &'static str)]);

/// Con lo que se puede empezar. En el orden de los botones del panel.
pub const EXAMPLES: [Example; 5] = [
    (
        "En blanco",
        &[
            (Tongue::C, include_str!("../scripts/ejemplos/blanco.c")),
            (Tongue::Zig, include_str!("../scripts/ejemplos/blanco.zig")),
            (Tongue::Machine, include_str!("../scripts/ejemplos/blanco.S")),
            (Tongue::Fortran, include_str!("../scripts/ejemplos/blanco.f90")),
        ],
    ),
    ("Girar y latir", &[(Tongue::C, include_str!("../scripts/ejemplos/latir.c")), (Tongue::Zig, include_str!("../scripts/ejemplos/latir.zig")), (Tongue::Fortran, include_str!("../scripts/ejemplos/latir.f90"))]),
    ("Perseguir", &[(Tongue::C, include_str!("../scripts/ejemplos/perseguir.c")), (Tongue::Zig, include_str!("../scripts/ejemplos/perseguir.zig")), (Tongue::Fortran, include_str!("../scripts/ejemplos/perseguir.f90"))]),
    ("Puerta", &[(Tongue::C, include_str!("../scripts/ejemplos/puerta.c")), (Tongue::Zig, include_str!("../scripts/ejemplos/puerta.zig")), (Tongue::Fortran, include_str!("../scripts/ejemplos/puerta.f90"))]),
    ("Disparar", &[(Tongue::C, include_str!("../scripts/ejemplos/disparar.c")), (Tongue::Zig, include_str!("../scripts/ejemplos/disparar.zig")), (Tongue::Fortran, include_str!("../scripts/ejemplos/disparar.f90"))]),
];

#[cfg(test)]
mod tests {
    use super::*;

    fn host(sources: &[Source]) -> (Host, Moment) {
        let program = build(sources, true).unwrap_or_else(|e| panic!("{e:?}"));
        let named = (0..sources.len()).map(|i| Named { id: i as u32, script: Some(i), name: format!("Cosa {i}") }).collect::<Vec<_>>();
        let host = Host::start(&program, &named).unwrap();
        let count = sources.len() as u32;
        let pose = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0];
        let seen = (0..count).map(|id| Seen { id, pose, ..Seen::default() }).collect();
        (host, Moment { seconds: 0.5, next: count + 1, player: count, seen, ..Moment::default() })
    }

    fn ready() -> bool {
        is_ready()
    }

    #[test]
    fn every_language_moves_its_object() {
        if !ready() {
            return;
        }
        let c = "#include \"edilpir.h\"\nvoid al_empezar(Objeto yo) { mensaje(\"soy %s\", nombre(yo)); }\nvoid al_actualizar(Objeto yo, float s) { mover(yo, 2 * s, 0, 0); if (hay_paso(posicion(yo), (Punto){9, 0, 0})) puntos(3); }";
        let z = "const e = @import(\"edilpir.zig\");\npub fn al_actualizar(yo: e.Objeto, s: f32) !void { e.mover(yo, 0, 4 * s, 0); const c = e.copiar(yo); e.colorear(c, 1, 0, 9); }";
        let machine = include_str!("../scripts/ejemplos/blanco.S");
        let sources = [(Tongue::C, c.to_owned()), (Tongue::Zig, z.to_owned()), (Tongue::Machine, machine.to_owned())];
        let (mut host, moment) = host(&sources);
        let asked = host.step(&moment, |_, to| to == [9.0, 0.0, 0.0], &sources).unwrap();
        let at = |x, y, turn| [x, y, 0.0, 0.0, turn, 0.0, 1.0, 1.0, 1.0];
        let by = |k: usize, v: f32| std::array::from_fn(|i| if i == k { v } else { 0.0 });
        let copy = sources.len() as u32 + 1;
        let mut expected = vec![Ask::Say("soy Cosa 0".into()), Ask::Lead(0, at(1.0, 0.0, 0.0), by(0, 1.0)), Ask::Points(3.0)];
        expected.extend([Ask::Lead(1, at(0.0, 2.0, 0.0), by(1, 2.0)), Ask::Copy(1, copy), Ask::Paint(copy, [1.0, 0.0, 1.0])]);
        assert_eq!(asked[..6], expected);
        assert!(matches!(asked[6], Ask::Lead(2, pose, _) if (pose[4] - 45f32.to_radians()).abs() < 1e-5), "{:?}", asked[6]);
        // La copia también se mueve, desde la imagen siguiente, y el que aparece por su cuenta.
        let fresh = vec![Named { id: copy + 1, script: Some(0), name: "Hija".into() }];
        let next = Moment { next: copy + 2, seen: Vec::new(), fresh, ..moment };
        let asked = host.step(&next, |_, _| false, &sources).unwrap();
        let moved = |who: u32| asked.iter().any(|a| matches!(a, Ask::Lead(id, ..) if *id == who));
        assert!(moved(copy) && moved(copy + 1) && asked.contains(&Ask::Say("soy Hija".into())) && !asked.contains(&Ask::Points(3.0)));
    }

    #[test]
    fn faults_say_where_and_nothing_else_stops() {
        if !ready() {
            return;
        }
        let fault = |tongue: Tongue, body: &str| {
            let text = match tongue {
                Tongue::Zig => format!("const e = @import(\"edilpir.zig\");\nvar cero: u32 = 0;\npub fn al_actualizar(yo: e.Objeto, s: f32) void {{\n_ = s;\n{body}\n}}"),
                _ => format!("#include \"edilpir.h\"\nint cero;\nint hondo(int n) {{ volatile char a[999]; a[0] = n; return n < 0 ? 0 : hondo(n / 2 + 1) + a[0]; }}\nvoid al_actualizar(Objeto yo, float s) {{\n{body}\n}}"),
            };
            let sources = [(tongue, text)];
            let (mut host, moment) = host(&sources);
            host.step(&moment, |_, _| false, &sources).unwrap_err()
        };
        // Cada uno espera a los demás, así que van a la vez.
        std::thread::scope(|s| {
            let runs = [
                (Tongue::C, "int v[3] = {0}; puntos(v[yo + 4 + cero]);", 5, "se sale de la lista"),
                (Tongue::C, "puntos(5 / cero);", 5, "una división entre cero"),
                (Tongue::C, "for (;;) cero += 0 * tecla('A');", 0, "no acaba nunca"),
                (Tongue::C, "puntos(hondo(1));", 0, "se llama a sí mismo sin parar"),
                (Tongue::Zig, "const v = [_]f32{ 1, 2, 3 }; e.puntos(v[yo + 5 + cero]);", 5, "se sale de la lista"),
                (Tongue::Zig, "cero -= yo;", 5, "el número no cabe en un entero"),
            ]
            .map(|(tongue, body, line, text)| (s.spawn(move || fault(tongue, body)), line, text));
            for (run, line, text) in runs {
                let fault = run.join().unwrap();
                let named = cfg!(windows) || text != "se llama a sí mismo sin parar";
                assert!(fault.line == line && (!named || fault.text.contains(text)), "{text}: {fault:?}");
            }
        });
    }

    #[test]
    fn mistakes_are_told_in_their_line() {
        if !ready() {
            return;
        }
        let c = (Tongue::C, "#include \"edilpir.h\"\nvoid al_actualizar(Objeto yo, float s) {\n    moverr(yo, 1, 0, 0);\n    girar(yo, 1, 0, 0)\n}".to_owned());
        let zig = (Tongue::Zig, "const e = @import(\"edilpir.zig\");\npub fn al_empezar(yo: e.Objeto) void {\n    var a: u32 = 1;\n}".to_owned());
        let (c, zig) = std::thread::scope(|s| {
            let c = s.spawn(|| check(&c));
            (c.join().unwrap().unwrap_err(), check(&zig).unwrap_err())
        });
        assert!(c.iter().any(|f| f.line == 3 && f.text.contains("«moverr»")) && c.iter().any(|f| f.line == 4 && f.text.contains("«;»")), "{c:?}");
        assert!(zig.iter().any(|f| f.line == 3 || f.line == 2), "{zig:?}");
    }

    #[test]
    fn fortran_says_what_is_wrong_too() {
        if !ready() || fortran().is_err() {
            return;
        }
        let whole = |body: &str| {
            let text = format!("SUBROUTINE AL_ACTUALIZAR(yo, s)\n use edilpir\n integer, intent(in) :: yo\n real, intent(in) :: s\n integer :: i\n real :: v(3)\n i = yo + 4\n v = s\n{body}\nend subroutine");
            (Tongue::Fortran, text)
        };
        let told = |body: &str| check(&whole(body)).unwrap_err();
        for (body, words) in [
            ("call mver(yo, 1.0, 0.0, 0.0)", "«mver»"),
            ("v(1) = nada", "«nada»"),
            ("call mover(yo, 1, 0.0, 0.0)", "1.0 en vez de 1"),
            ("call mensaje('hola)", "comillas"),
            ("call avanzar(yo)", "faltan valores"),
        ] {
            let faults = told(body);
            assert!(faults.iter().any(|f| f.line == 9 && f.text.contains(words)), "{body}: {faults:?}");
        }
        // Y al ejecutarlo, la línea y el objeto.
        let sources = [whole("call puntos(v(i))")];
        let (mut first, moment) = host(&sources);
        let fault = first.step(&moment, |_, _| false, &sources).unwrap_err();
        assert!(fault.line == 9 && fault.text == "se sale de la lista" && fault.object.as_deref() == Some("Cosa 0"), "{fault:?}");
        // Con sus propias funciones de escribir y dos números en un mensaje.
        let sources = [whole("print '(A,F5.2)', 'va', s\ncall mensaje('a %g de', v(1), 7.0)\ncall puntos(real(buscar('Cosa 0')))")];
        let (mut first, moment) = host(&sources);
        let asked = first.step(&moment, |_, _| false, &sources).unwrap();
        assert_eq!(asked, [Ask::Say("a 0.5 de 7".into()), Ask::Points(1.0)]);
        let found = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(10));
            first.notes().iter().any(|n| n.trim() == "va 0.50")
        });
        assert!(found);
    }

    #[test]
    fn examples_compile_and_run_in_both_ways() {
        if !ready() {
            return;
        }
        let fits = |t: Tongue| t != Tongue::Fortran || fortran().is_ok();
        let sources: Vec<Source> = EXAMPLES.iter().flat_map(|(_, all)| all.iter().filter(|e| fits(e.0)).map(|&(t, s)| (t, s.to_owned()))).collect();
        let (mut host, moment) = host(&sources);
        for _ in 0..3 {
            host.step(&moment, |_, _| true, &sources).unwrap_or_else(|f| panic!("{f:?}"));
        }
        let program = build(&sources, false).unwrap();
        let mut fast = Host::start(&program, &[Named { id: 0, script: Some(1), name: "Uno".into() }]).unwrap();
        fast.step(&Moment { player: 5, next: 9, ..moment }, |_, _| true, &sources).unwrap();
    }
}
