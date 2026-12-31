//! Implementación directa sobre Win32 (user32, gdi32 y shell32).

use crate::{Answer, Button, Event, FileKind, Font, Glyph, Key, Modifiers, Pointer};
use std::cell::{Cell, RefCell};
use std::ffi::{OsString, c_void};
use std::os::windows::ffi::OsStringExt;
use std::path::PathBuf;
use std::ptr::{null, null_mut};
use std::sync::OnceLock;

type Handle = *mut c_void;
type WndProc = unsafe extern "system" fn(Handle, u32, usize, isize) -> isize;

#[repr(C)]
struct WndClassEx {
    size: u32,
    style: u32,
    wnd_proc: WndProc,
    class_extra: i32,
    window_extra: i32,
    instance: Handle,
    icon: Handle,
    cursor: Handle,
    background: Handle,
    menu_name: *const u16,
    class_name: *const u16,
    small_icon: Handle,
}

#[repr(C)]
#[derive(Default)]
struct Rect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[repr(C)]
struct Msg {
    window: Handle,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    x: i32,
    y: i32,
}

#[repr(C)]
struct BitmapInfoHeader {
    size: u32,
    width: i32,
    height: i32,
    planes: u16,
    bit_count: u16,
    compression: u32,
    size_image: u32,
    x_pels_per_meter: i32,
    y_pels_per_meter: i32,
    colors_used: u32,
    colors_important: u32,
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GetModuleHandleW(name: *const u16) -> Handle;
    fn GlobalAlloc(flags: u32, size: usize) -> Handle;
    fn GlobalLock(block: Handle) -> Handle;
    fn GlobalUnlock(block: Handle) -> i32;
    fn GlobalSize(block: Handle) -> usize;
}

const UNICODE_TEXT: u32 = 13;

#[link(name = "user32")]
unsafe extern "system" {
    fn RegisterClassExW(class: *const WndClassEx) -> u16;
    fn CreateWindowExW(
        ex_style: u32,
        class: *const u16,
        title: *const u16,
        style: u32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        parent: Handle,
        menu: Handle,
        instance: Handle,
        param: *const c_void,
    ) -> Handle;
    fn DefWindowProcW(window: Handle, message: u32, wparam: usize, lparam: isize) -> isize;
    fn DestroyWindow(window: Handle) -> i32;
    fn PostQuitMessage(code: i32);
    fn GetMessageW(msg: *mut Msg, window: Handle, min: u32, max: u32) -> i32;
    fn TranslateMessage(msg: *const Msg) -> i32;
    fn DispatchMessageW(msg: *const Msg) -> isize;
    fn ShowWindow(window: Handle, command: i32) -> i32;
    fn SetCursor(cursor: Handle) -> Handle;
    fn SetCursorPos(x: i32, y: i32) -> i32;
    fn ClientToScreen(window: Handle, point: *mut [i32; 2]) -> i32;
    fn LoadCursorW(instance: Handle, name: *const u16) -> Handle;
    fn LoadImageW(instance: Handle, name: *const u16, kind: u32, w: i32, h: i32, flags: u32) -> Handle;
    fn GetSystemMetrics(index: i32) -> i32;
    fn SetWindowTextW(window: Handle, text: *const u16) -> i32;
    fn GetClientRect(window: Handle, rect: *mut Rect) -> i32;
    fn InvalidateRect(window: Handle, rect: *const Rect, erase: i32) -> i32;
    fn ValidateRect(window: Handle, rect: *const Rect) -> i32;
    fn GetDC(window: Handle) -> Handle;
    fn ReleaseDC(window: Handle, dc: Handle) -> i32;
    fn SetCapture(window: Handle) -> Handle;
    fn ReleaseCapture() -> i32;
    fn SetProcessDpiAwarenessContext(context: isize) -> i32;
    fn GetDpiForWindow(window: Handle) -> u32;
    fn GetKeyState(key: i32) -> i16;
    fn GetActiveWindow() -> Handle;
    fn OpenClipboard(owner: Handle) -> i32;
    fn CloseClipboard() -> i32;
    fn EmptyClipboard() -> i32;
    fn GetClipboardData(format: u32) -> Handle;
    fn SetClipboardData(format: u32, block: Handle) -> Handle;
    fn MessageBoxW(window: Handle, text: *const u16, title: *const u16, kind: u32) -> i32;
    fn SetWindowPos(w: Handle, after: Handle, x: i32, y: i32, cx: i32, cy: i32, flags: u32) -> i32;
}

#[link(name = "gdi32")]
unsafe extern "system" {
    fn StretchDIBits(
        dc: Handle,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        source_x: i32,
        source_y: i32,
        source_width: i32,
        source_height: i32,
        bits: *const c_void,
        info: *const BitmapInfoHeader,
        usage: u32,
        operation: u32,
    ) -> i32;
}

#[link(name = "gdi32")]
unsafe extern "system" {
    fn CreateCompatibleDC(dc: Handle) -> Handle;
    fn DeleteDC(dc: Handle) -> i32;
    fn CreateDIBSection(
        dc: Handle,
        info: *const BitmapInfoHeader,
        usage: u32,
        bits: *mut *mut c_void,
        section: Handle,
        offset: u32,
    ) -> Handle;
    fn SelectObject(dc: Handle, object: Handle) -> Handle;
    fn DeleteObject(object: Handle) -> i32;
    fn CreateFontW(
        height: i32,
        width: i32,
        escapement: i32,
        orientation: i32,
        weight: i32,
        italic: u32,
        underline: u32,
        strike_out: u32,
        char_set: u32,
        out_precision: u32,
        clip_precision: u32,
        quality: u32,
        pitch_and_family: u32,
        face: *const u16,
    ) -> Handle;
    fn SetTextColor(dc: Handle, color: u32) -> u32;
    fn SetBkColor(dc: Handle, color: u32) -> u32;
    fn TextOutW(dc: Handle, x: i32, y: i32, text: *const u16, length: i32) -> i32;
    fn GetTextExtentPoint32W(dc: Handle, text: *const u16, length: i32, size: *mut [i32; 2]) -> i32;
    fn GdiFlush() -> i32;
}

#[repr(C)]
struct OpenFileName {
    size: u32,
    owner: Handle,
    instance: Handle,
    filter: *const u16,
    custom_filter: *mut u16,
    max_custom_filter: u32,
    filter_index: u32,
    file: *mut u16,
    max_file: u32,
    file_title: *mut u16,
    max_file_title: u32,
    initial_dir: *const u16,
    title: *const u16,
    flags: u32,
    file_offset: u16,
    file_extension: u16,
    default_extension: *const u16,
    custom_data: isize,
    hook: *const c_void,
    template_name: *const u16,
    reserved: *mut c_void,
    reserved_flags: u32,
    flags_ex: u32,
}

#[link(name = "comdlg32")]
unsafe extern "system" {
    fn GetOpenFileNameW(info: *mut OpenFileName) -> i32;
    fn GetSaveFileNameW(info: *mut OpenFileName) -> i32;
}

#[link(name = "shell32")]
unsafe extern "system" {
    fn DragAcceptFiles(window: Handle, accept: i32);
    fn DragQueryFileW(drop: Handle, index: u32, buffer: *mut u16, length: u32) -> u32;
    fn DragFinish(drop: Handle);
}

const WM_DESTROY: u32 = 0x0002;
const WM_SIZE: u32 = 0x0005;
const WM_PAINT: u32 = 0x000F;
const WM_CLOSE: u32 = 0x0010;
const WM_ERASEBKGND: u32 = 0x0014;
const WM_SETCURSOR: u32 = 0x0020;
const WM_CHAR: u32 = 0x0102;
const WM_KILLFOCUS: u32 = 0x0008;
const WM_KEYDOWN: u32 = 0x0100;
const WM_KEYUP: u32 = 0x0101;
const WM_SYSKEYDOWN: u32 = 0x0104;
const WM_DPICHANGED: u32 = 0x02E0;
const WM_MOUSEMOVE: u32 = 0x0200;
const WM_LBUTTONDOWN: u32 = 0x0201;
const WM_LBUTTONUP: u32 = 0x0202;
const WM_RBUTTONDOWN: u32 = 0x0204;
const WM_RBUTTONUP: u32 = 0x0205;
const WM_MBUTTONDOWN: u32 = 0x0207;
const WM_MBUTTONUP: u32 = 0x0208;
const WM_MOUSEWHEEL: u32 = 0x020A;
const WM_DROPFILES: u32 = 0x0233;

const HTCLIENT: isize = 1;

const MK_LBUTTON: usize = 0x01;
const MK_RBUTTON: usize = 0x02;
const MK_SHIFT: usize = 0x04;
const MK_CONTROL: usize = 0x08;
const MK_MBUTTON: usize = 0x10;

type Handler = Box<dyn FnMut(&Window, Event)>;

thread_local! {
    static HANDLER: RefCell<Option<Handler>> = const { RefCell::new(None) };
    static POINTER: Cell<Pointer> = const { Cell::new(Pointer::Arrow) };
    /// Primera mitad de una letra que llega en dos mensajes.
    static HALF: Cell<u16> = const { Cell::new(0) };
}

pub struct Window {
    handle: Handle,
}

impl Window {
    /// Tamaño en píxeles de la zona de dibujo.
    pub fn size(&self) -> (usize, usize) {
        let mut rect = Rect::default();
        // SAFETY: `rect` es válido durante la llamada.
        unsafe { GetClientRect(self.handle, &mut rect) };
        (rect.right.max(0) as usize, rect.bottom.max(0) as usize)
    }

    /// Varias peticiones seguidas producen un solo `Event::Redraw`.
    pub fn request_redraw(&self) {
        // SAFETY: un rectángulo nulo significa toda la ventana.
        unsafe { InvalidateRect(self.handle, null(), 0) };
    }

    /// Como `request_redraw`, pero se puede llamar desde cualquier hilo.
    pub fn waker(&self) -> impl Fn() + Send + Sync + use<> {
        let handle = self.handle as usize;
        move || {
            // SAFETY: InvalidateRect admite otros hilos y falla sin más si la
            // ventana ya no existe.
            unsafe { InvalidateRect(handle as Handle, null(), 0) };
        }
    }

    pub fn set_title(&self, title: &str) {
        // SAFETY: la cadena termina en cero y vive durante la llamada.
        unsafe { SetWindowTextW(self.handle, wide(title).as_ptr()) };
    }

    pub fn set_pointer(&self, pointer: Pointer) {
        if POINTER.replace(pointer) != pointer {
            show_pointer();
            if pointer == Pointer::Hidden {
                recenter(self.handle);
            }
        }
    }

    /// Cierra la ventana, lo que termina `run`.
    pub fn close(&self) {
        // SAFETY: la ventana es de este hilo.
        unsafe { DestroyWindow(self.handle) };
    }

    /// Escala de pantalla: 1 a 96 ppp.
    pub fn scale(&self) -> f32 {
        // SAFETY: solo consulta la ventana.
        (unsafe { GetDpiForWindow(self.handle) }).max(96) as f32 / 96.0
    }

    pub fn open_file(&self, kind: FileKind) -> Option<PathBuf> {
        const FILE_MUST_EXIST: u32 = 0x1000;
        self.file_dialog(kind, FILE_MUST_EXIST, GetOpenFileNameW)
    }

    /// Pide confirmación si el archivo ya existe.
    pub fn save_file(&self, kind: FileKind) -> Option<PathBuf> {
        const OVERWRITE_PROMPT: u32 = 0x2;
        self.file_dialog(kind, OVERWRITE_PROMPT, GetSaveFileNameW)
    }

    fn file_dialog(
        &self,
        kind: FileKind,
        flags: u32,
        show: unsafe extern "system" fn(*mut OpenFileName) -> i32,
    ) -> Option<PathBuf> {
        const NO_CHANGE_DIR: u32 = 0x8;
        const PATH_MUST_EXIST: u32 = 0x800;
        const HIDE_READ_ONLY: u32 = 0x4;
        let patterns: Vec<String> = kind.extensions.iter().map(|e| format!("*.{e}")).collect();
        let filter = wide(&format!("{}\0{}\0", kind.name, patterns.join(";")));
        let extension = wide(kind.extensions[0]);
        let mut file = vec![0u16; 32768];
        // SAFETY: cero es válido en todos los campos; los punteros viven durante
        // la llamada y `max_file` es la capacidad real de `file`.
        let accepted = unsafe {
            let mut info: OpenFileName = std::mem::zeroed();
            info.size = size_of::<OpenFileName>() as u32;
            info.owner = self.handle;
            info.filter = filter.as_ptr();
            info.file = file.as_mut_ptr();
            info.max_file = file.len() as u32;
            info.default_extension = extension.as_ptr();
            info.flags = flags | NO_CHANGE_DIR | PATH_MUST_EXIST | HIDE_READ_ONLY;
            show(&mut info) != 0
        };
        let length = file.iter().position(|&c| c == 0)?;
        accepted.then(|| PathBuf::from(OsString::from_wide(&file[..length])))
    }

    pub fn ask(&self, question: &str) -> Answer {
        const YES_NO_CANCEL: u32 = 0x3;
        const ICON_WARNING: u32 = 0x30;
        let (text, title) = (wide(question), wide("Edilpir"));
        // SAFETY: las cadenas terminan en cero y viven durante la llamada.
        let answer = unsafe {
            MessageBoxW(self.handle, text.as_ptr(), title.as_ptr(), YES_NO_CANCEL | ICON_WARNING)
        };
        match answer {
            6 => Answer::Yes,
            7 => Answer::No,
            _ => Answer::Cancel,
        }
    }

    /// Muestra una imagen `0x00RRGGBB`, fila superior primero.
    pub fn present(&self, pixels: &[u32], width: usize, height: usize) {
        assert_eq!(pixels.len(), width * height);
        if pixels.is_empty() {
            return;
        }
        let (w, h) = (width as i32, height as i32);
        let info = BitmapInfoHeader {
            size: size_of::<BitmapInfoHeader>() as u32,
            width: w,
            height: -h, // negativo: la primera fila es la superior
            planes: 1,
            bit_count: 32,
            compression: 0,
            size_image: 0,
            x_pels_per_meter: 0,
            y_pels_per_meter: 0,
            colors_used: 0,
            colors_important: 0,
        };
        const SRCCOPY: u32 = 0x00CC_0020;
        // SAFETY: `pixels` contiene exactamente las filas que describe `info`.
        unsafe {
            let dc = GetDC(self.handle);
            StretchDIBits(dc, 0, 0, w, h, 0, 0, w, h, pixels.as_ptr().cast(), &info, 0, SRCCOPY);
            ReleaseDC(self.handle, dc);
        }
    }
}

/// Archivo de una fuente TrueType del sistema, para hacer textos con volumen. Con trazos
/// gruesos, que son los que mejor quedan.
pub fn font_file() -> Option<&'static [u8]> {
    static FOUND: OnceLock<Option<Vec<u8>>> = OnceLock::new();
    let find = || {
        let folder = PathBuf::from(std::env::var_os("WINDIR")?).join("Fonts");
        ["segoeuib.ttf", "arialbd.ttf", "seguisb.ttf", "segoeui.ttf", "arial.ttf"].iter().find_map(|name| std::fs::read(folder.join(name)).ok())
    };
    FOUND.get_or_init(find).as_deref()
}

/// Dibuja Segoe UI con GDI a la altura de línea indicada, en píxeles.
pub fn rasterize_font(height: usize) -> Font {
    rasterize("Segoe UI", height)
}

/// Lo mismo, con una letra en la que todas miden igual: para el código.
pub fn rasterize_code(height: usize) -> Font {
    rasterize("Consolas", height)
}

/// El texto del portapapeles, si lo hay.
pub fn clipboard() -> Option<String> {
    // SAFETY: el bloque es de Windows y no se libera; se lee mientras está bloqueado, y no
    // más de lo que mide.
    unsafe {
        let window = GetActiveWindow();
        if window.is_null() || OpenClipboard(window) == 0 {
            return None;
        }
        let block = GetClipboardData(UNICODE_TEXT);
        let start: *const u16 = if block.is_null() { null() } else { GlobalLock(block).cast() };
        let text = (!start.is_null()).then(|| {
            let all = std::slice::from_raw_parts(start, GlobalSize(block) / 2);
            let text = String::from_utf16_lossy(&all[..all.iter().position(|&c| c == 0).unwrap_or(all.len())]);
            GlobalUnlock(block);
            text
        });
        CloseClipboard();
        text
    }
}

/// Sin una ventana propia delante, como en las pruebas, el de quien usa el ordenador no se toca.
pub fn set_clipboard(text: &str) {
    const MOVEABLE: u32 = 2;
    let text = wide(&text.replace('\n', "\r\n"));
    // SAFETY: el bloque mide lo que se copia en él, y al darlo pasa a ser de Windows.
    unsafe {
        let window = GetActiveWindow();
        if window.is_null() || OpenClipboard(window) == 0 {
            return;
        }
        EmptyClipboard();
        let block = GlobalAlloc(MOVEABLE, text.len() * 2);
        let to: *mut u16 = if block.is_null() { null_mut() } else { GlobalLock(block).cast() };
        if !to.is_null() {
            std::ptr::copy_nonoverlapping(text.as_ptr(), to, text.len());
            GlobalUnlock(block);
            SetClipboardData(UNICODE_TEXT, block);
        }
        CloseClipboard();
    }
}

fn rasterize(face: &str, height: usize) -> Font {
    const ANTIALIASED: u32 = 4;
    let h = height as i32;
    let w = h * 2;
    // SAFETY: `bits` apunta a w * h píxeles de 32 bits mientras viva `bitmap`;
    // GdiFlush asegura que GDI ha terminado antes de leerlos.
    unsafe {
        let dc = CreateCompatibleDC(null_mut());
        let mut info: BitmapInfoHeader = std::mem::zeroed();
        info.size = size_of::<BitmapInfoHeader>() as u32;
        (info.width, info.height, info.planes, info.bit_count) = (w, -h, 1, 32);
        let mut bits: *mut c_void = null_mut();
        let bitmap = CreateDIBSection(dc, &info, 0, &mut bits, null_mut(), 0);
        let face = wide(face);
        let font = CreateFontW(h, 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, ANTIALIASED, 0, face.as_ptr());
        if bitmap.is_null() || font.is_null() {
            DeleteObject(bitmap);
            DeleteObject(font);
            DeleteDC(dc);
            return Font::default();
        }
        let old_bitmap = SelectObject(dc, bitmap);
        let old_font = SelectObject(dc, font);
        SetTextColor(dc, 0x00FF_FFFF);
        SetBkColor(dc, 0);
        let bits: *mut u32 = bits.cast();
        let mut coverage = Vec::new();
        let glyphs = (32u16..256)
            .map(|c| {
                std::ptr::write_bytes(bits, 0, (w * h) as usize);
                let mut size = [0i32; 2];
                GetTextExtentPoint32W(dc, &c, 1, &mut size);
                TextOutW(dc, 0, 0, &c, 1);
                GdiFlush();
                let width = size[0].clamp(0, w) as usize;
                let pixels = std::slice::from_raw_parts(bits, (w * h) as usize);
                let start = coverage.len() as u32;
                coverage.extend(pixels.chunks(w as usize).flat_map(|row| row[..width].iter().map(|p| *p as u8)));
                Glyph { start, width: width as u32 }
            })
            .collect();
        SelectObject(dc, old_font);
        SelectObject(dc, old_bitmap);
        DeleteObject(font);
        DeleteObject(bitmap);
        DeleteDC(dc);
        Font { height, glyphs, coverage }
    }
}

/// Lleva el puntero al centro de la ventana.
fn recenter(window: Handle) {
    let mut rect = Rect::default();
    // SAFETY: `rect` vive durante las llamadas.
    unsafe {
        GetClientRect(window, &mut rect);
        let mut at = [rect.right / 2, rect.bottom / 2];
        ClientToScreen(window, &mut at);
        SetCursorPos(at[0], at[1]);
    }
}

/// La tecla de un código de Windows.
fn key(code: usize) -> Option<Key> {
    Some(match code {
        0x08 => Key::Backspace,
        0x09 => Key::Tab,
        0x0D => Key::Enter,
        0x10 => Key::Shift,
        0x1B => Key::Escape,
        0x20 => Key::Space,
        0x21 => Key::PageUp,
        0x22 => Key::PageDown,
        0x23 => Key::End,
        0x24 => Key::Home,
        0x25 => Key::Left,
        0x26 => Key::Up,
        0x27 => Key::Right,
        0x28 => Key::Down,
        0x2E => Key::Delete,
        0x30..=0x39 | 0x41..=0x5A => Key::Char(code as u8 as char),
        // Teclado numérico; la coma también separa decimales.
        0x60..=0x69 => Key::Pad((b'0' + (code - 0x60) as u8) as char),
        0x6E => Key::Pad('.'),
        0xBC | 0xBE => Key::Char('.'),
        0x6D | 0xBD => Key::Char('-'),
        0x6B | 0xBB => Key::Char('+'),
        0x71 => Key::F2,
        0x72 => Key::F3,
        0x73 => Key::F4,
        0x74 => Key::F5,
        0x7B => Key::F12,
        _ => return None,
    })
}

fn show_pointer() {
    let name = match POINTER.get() {
        // SAFETY: sin puntero no se ve ninguno.
        Pointer::Hidden => {
            unsafe { SetCursor(null_mut()) };
            return;
        }
        Pointer::Arrow => 32512,
        Pointer::Text => 32513,
        Pointer::Wide => 32644,
        Pointer::Tall => 32645,
    };
    // SAFETY: son punteros del propio Windows, que no hay que liberar.
    unsafe { SetCursor(LoadCursorW(null_mut(), name as *const u16)) };
}

fn key_modifiers() -> Modifiers {
    // SAFETY: solo consulta el teclado.
    let held = |key| unsafe { GetKeyState(key) } < 0;
    Modifiers { ctrl: held(0x11), shift: held(0x10) }
}

/// Abre la ventana y atiende eventos hasta que se cierra.
pub fn run(
    title: &str,
    width: i32,
    height: i32,
    handler: impl FnMut(&Window, Event) + 'static,
) -> Result<(), String> {
    const CS_REDRAW: u32 = 0x0001 | 0x0002;
    const WS_OVERLAPPEDWINDOW: u32 = 0x00CF_0000;
    const CW_USEDEFAULT: i32 = i32::MIN;
    const IDC_ARROW: *const u16 = 32512 as *const u16;
    const SW_SHOW: i32 = 5;
    const PER_MONITOR_AWARE_V2: isize = -4;

    HANDLER.with(|h| *h.borrow_mut() = Some(Box::new(handler)));
    let class_name = wide("EdilpirWindow");
    // SAFETY: las estructuras siguen la disposición de Win32 y los punteros
    // viven durante las llamadas que los usan.
    unsafe {
        SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2);
        let instance = GetModuleHandleW(null());
        // El icono del ejecutable, si lo lleva, al tamaño que pide cada sitio.
        let icon = |metric| {
            const IMAGE_ICON: u32 = 1;
            const LR_SHARED: u32 = 0x8000;
            let n = GetSystemMetrics(metric);
            LoadImageW(instance, std::ptr::without_provenance(1), IMAGE_ICON, n, n, LR_SHARED)
        };
        let class = WndClassEx {
            size: size_of::<WndClassEx>() as u32,
            style: CS_REDRAW,
            wnd_proc,
            class_extra: 0,
            window_extra: 0,
            instance,
            icon: icon(11),
            cursor: LoadCursorW(null_mut(), IDC_ARROW),
            background: null_mut(),
            menu_name: null(),
            class_name: class_name.as_ptr(),
            small_icon: icon(49),
        };
        if RegisterClassExW(&class) == 0 {
            return Err(format!("RegisterClassExW: {}", std::io::Error::last_os_error()));
        }
        let window = CreateWindowExW(
            0,
            class_name.as_ptr(),
            wide(title).as_ptr(),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            width,
            height,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if window.is_null() {
            return Err(format!("CreateWindowExW: {}", std::io::Error::last_os_error()));
        }
        DragAcceptFiles(window, 1);
        ShowWindow(window, SW_SHOW);

        let mut msg: Msg = std::mem::zeroed();
        while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    HANDLER.with(|h| h.borrow_mut().take());
    Ok(())
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

fn mouse_modifiers(wparam: usize) -> Modifiers {
    Modifiers { ctrl: wparam & MK_CONTROL != 0, shift: wparam & MK_SHIFT != 0 }
}

fn position(lparam: isize) -> (i32, i32) {
    (lparam as i16 as i32, (lparam >> 16) as i16 as i32)
}

/// Saca el manejador mientras se ejecuta: si Windows reentra en `wnd_proc`
/// (por ejemplo, al cambiar el título), el evento anidado se ignora.
fn emit(handle: Handle, event: Event) {
    if let Some(mut handler) = HANDLER.with(|h| h.borrow_mut().take()) {
        handler(&Window { handle }, event);
        HANDLER.with(|h| *h.borrow_mut() = Some(handler));
    }
}

unsafe extern "system" fn wnd_proc(
    window: Handle,
    message: u32,
    wparam: usize,
    lparam: isize,
) -> isize {
    // SAFETY: Windows nos pasa un `window` válido y parámetros acordes al mensaje.
    unsafe {
        match message {
            WM_PAINT => {
                // Antes de dibujar, para no perder peticiones hechas mientras tanto.
                ValidateRect(window, null());
                emit(window, Event::Redraw);
            }
            WM_ERASEBKGND => return 1,
            WM_SIZE => {
                InvalidateRect(window, null(), 0);
            }
            WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN => {
                SetCapture(window);
                let button = match message {
                    WM_LBUTTONDOWN => Button::Left,
                    WM_RBUTTONDOWN => Button::Right,
                    _ => Button::Middle,
                };
                let (x, y) = position(lparam);
                emit(window, Event::MouseDown { button, x, y, modifiers: mouse_modifiers(wparam) });
            }
            WM_LBUTTONUP | WM_RBUTTONUP | WM_MBUTTONUP => {
                if wparam & (MK_LBUTTON | MK_RBUTTON | MK_MBUTTON) == 0 {
                    ReleaseCapture();
                }
                let button = match message {
                    WM_LBUTTONUP => Button::Left,
                    WM_RBUTTONUP => Button::Right,
                    _ => Button::Middle,
                };
                let (x, y) = position(lparam);
                emit(window, Event::MouseUp { button, x, y });
            }
            WM_MOUSEMOVE => {
                let (x, y) = position(lparam);
                if POINTER.get() == Pointer::Hidden {
                    let mut rect = Rect::default();
                    GetClientRect(window, &mut rect);
                    let (dx, dy) = (x - rect.right / 2, y - rect.bottom / 2);
                    // Volver al centro también avisa, con cero.
                    if (dx, dy) != (0, 0) {
                        recenter(window);
                        emit(window, Event::Turn { dx, dy });
                    }
                    return 0;
                }
                let modifiers = mouse_modifiers(wparam);
                emit(window, Event::MouseMove { x, y, modifiers });
            }
            WM_SETCURSOR if lparam & 0xFFFF == HTCLIENT => {
                show_pointer();
                return 1;
            }
            WM_CHAR => {
                let unit = wparam as u16;
                let first = HALF.take();
                if (0xD800..0xDC00).contains(&unit) {
                    HALF.set(unit);
                } else {
                    let pair = [first, unit];
                    let units = if first == 0 { &pair[1..] } else { &pair[..] };
                    for letter in char::decode_utf16(units.iter().copied()).flatten() {
                        emit(window, Event::Text(letter));
                    }
                }
            }
            WM_DPICHANGED => {
                const NO_Z_ORDER_NO_ACTIVATE: u32 = 0x14;
                let r = &*(lparam as *const Rect);
                let (w, h) = (r.right - r.left, r.bottom - r.top);
                SetWindowPos(window, null_mut(), r.left, r.top, w, h, NO_Z_ORDER_NO_ACTIVATE);
            }
            WM_MOUSEWHEEL => {
                let steps = (wparam >> 16) as i16 as f32 / 120.0;
                emit(window, Event::Wheel(steps, mouse_modifiers(wparam)));
            }
            WM_KEYDOWN | WM_SYSKEYDOWN => {
                match key(wparam) {
                    // Las combinaciones con Alt son del sistema.
                    Some(key) if message == WM_KEYDOWN => {
                        emit(window, Event::Key(key, key_modifiers()));
                    }
                    _ => return DefWindowProcW(window, message, wparam, lparam),
                }
            }
            WM_KEYUP => {
                if let Some(key) = key(wparam) {
                    emit(window, Event::KeyUp(key));
                }
            }
            WM_KILLFOCUS => emit(window, Event::Blur),
            WM_DROPFILES => {
                let drop = wparam as Handle;
                let length = DragQueryFileW(drop, 0, null_mut(), 0);
                let mut buffer = vec![0u16; length as usize + 1];
                DragQueryFileW(drop, 0, buffer.as_mut_ptr(), length + 1);
                DragFinish(drop);
                let path = PathBuf::from(OsString::from_wide(&buffer[..length as usize]));
                emit(window, Event::FileDropped(path));
            }
            WM_CLOSE => emit(window, Event::CloseRequested),
            WM_DESTROY => PostQuitMessage(0),
            _ => return DefWindowProcW(window, message, wparam, lparam),
        }
    }
    0
}

#[repr(C)]
#[derive(Default)]
struct MemoryCounters {
    size: u32,
    page_faults: u32,
    peak_working_set: usize,
    working_set: usize,
    quotas: [usize; 4],
    pagefile: usize,
    peak_pagefile: usize,
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GetCurrentProcess() -> Handle;
    fn K32GetProcessMemoryInfo(process: Handle, info: *mut MemoryCounters, size: u32) -> i32;
}

/// Memoria privada del proceso en bytes.
pub fn memory_use() -> usize {
    let size = size_of::<MemoryCounters>() as u32;
    let mut info = MemoryCounters { size, ..Default::default() };
    // SAFETY: `info` tiene el tamaño indicado y vive durante la llamada.
    unsafe { K32GetProcessMemoryInfo(GetCurrentProcess(), &mut info, size) };
    info.pagefile
}
