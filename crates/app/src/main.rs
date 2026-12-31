//! Editor: `edilpir [proyecto.edil | modelo.glb | modelo.gltf | modelo.obj]`
#![windows_subsystem = "windows"]

use edilpir::package::{Package, carried};
use edilpir::{SOUNDS, Editor, Request, demo_scene, is_film, is_project, is_sound, load_scene, new_scene, save_png};
use edilpir_platform::{Answer, Event, FileKind, Window, run};
#[cfg(not(windows))]
use edilpir::dialogs::{Chooser, Dialog, Host, Question};
use std::path::{Path, PathBuf};
use std::sync::Arc;

const PROJECT: FileKind = FileKind { name: "Proyecto de Edilpir", extensions: &["edil"] };
const OPENABLE: FileKind =
    FileKind { name: "Proyecto o modelo", extensions: &["edil", "glb", "gltf", "obj", "wav", "mp3", "flac", "m4a", "ogg", "opus", "mp4", "mov", "m4v", "webm", "mkv", "avi"] };
const SOUND: FileKind = FileKind { name: "Sonido WAV, MP3, FLAC, M4A, OGG u OPUS", extensions: SOUNDS };
const CLIP: FileKind = FileKind { name: "Imagen o vídeo", extensions: &["png", "jpg", "jpeg", "mp4", "mov", "m4v", "webm", "mkv", "avi"] };
const MODEL: FileKind = FileKind { name: "Modelo glTF (.glb) u OBJ", extensions: &["glb", "obj"] };
const PNG: FileKind = FileKind { name: "Imagen PNG", extensions: &["png"] };
#[cfg(windows)]
const GAME: FileKind = FileKind { name: "Juego (programa)", extensions: &["exe"] };
#[cfg(not(windows))]
const GAME: FileKind = FileKind { name: "Juego (programa)", extensions: &["run"] };
const FILMS: [FileKind; 4] = [
    FileKind { name: "Vídeo MP4", extensions: &["mp4"] },
    FileKind { name: "Vídeo AVI", extensions: &["avi"] },
    FileKind { name: "Animación GIF", extensions: &["gif"] },
    FileKind { name: "Secuencia de imágenes PNG", extensions: &["png"] },
];
const IMAGE: FileKind =
    FileKind { name: "Imagen PNG o JPEG", extensions: &["png", "jpg", "jpeg"] };

fn handle(editor: &mut Editor, window: &Window, event: Event) {
    // Un clic se procesa en el acto: si se juntara con otro se perdería.
    let immediate =
        matches!(event, Event::Redraw | Event::MouseDown { .. } | Event::MouseUp { .. });
    if let Some(request) = editor.event(event)
        && fulfil(editor, window, request)
    {
        return;
    }
    if !immediate {
        return window.request_redraw();
    }
    let (width, height) = window.size();
    if width == 0 || height == 0 {
        return; // minimizada
    }
    let (pixels, again, request) = editor.draw(width, height, window.scale());
    window.present(pixels, width, height);
    window.set_title(&editor.title());
    window.set_pointer(editor.pointer());
    if let Some(request) = request
        && fulfil(editor, window, request)
    {
        return;
    }
    if again {
        window.request_redraw();
    }
}

/// Devuelve true si la ventana se ha cerrado.
fn fulfil(editor: &mut Editor, window: &Window, request: Request) -> bool {
    match request {
        Request::New => {
            if may_discard(editor, window) {
                editor.replace(new_scene(), None);
            }
        }
        Request::Begin(which) => {
            if may_discard(editor, window) {
                editor.begin(which);
            }
        }
        Request::Rescue => {
            if may_discard(editor, window) {
                editor.rescue();
            }
        }
        Request::Open => {
            if let Some(path) = choose(editor, window, OPENABLE, false) {
                open(editor, window, path);
            }
        }
        Request::OpenPath(path) => open(editor, window, path),
        Request::Save => {
            save(editor, window, false);
        }
        Request::SaveAs => {
            save(editor, window, true);
        }
        Request::ExportImage => {
            if let Some(path) = choose(editor, window, PNG, true) {
                editor.message = match save_png(&path, editor.view()) {
                    Ok(()) => format!("Imagen guardada: {}", path.display()),
                    Err(error) => error,
                };
            }
        }
        Request::ExportModel => {
            if let Some(path) = choose(editor, window, MODEL, true) {
                editor.message = match editor.document.scene.flattened().and_then(|s| edilpir_exchange::export(&s, &path)) {
                    Ok(()) => format!("Modelo guardado: {}", path.display()),
                    Err(error) => error,
                };
            }
        }
        Request::ExportSequence => {
            if let Some(path) = choose(editor, window, FILMS[editor.film_format()], true) {
                editor.export_sequence(&path);
            }
        }
        Request::ExportGame => {
            if let Some(path) = choose(editor, window, GAME, true) {
                editor.export_game(&path);
            }
        }
        Request::RunScripts => {
            let question = "Este proyecto trae scripts: programas que se ejecutan al jugar y pueden hacer lo mismo que cualquier otro. ¿Te fías de quien lo ha hecho?\n\nCon «No» se juega sin ellos.";
            match ask(editor, window, question) {
                Answer::Yes => editor.allow_scripts(true),
                Answer::No => editor.allow_scripts(false),
                Answer::Cancel => {}
            }
        }
        Request::OpenTexture(slot) => {
            if let Some(path) = choose(editor, window, IMAGE, false) {
                editor.set_texture(&path, slot);
            }
        }
        Request::OpenSound => {
            if let Some(path) = choose(editor, window, SOUND, false) {
                editor.add_sound(&path);
            }
        }
        Request::OpenClip => {
            if let Some(path) = choose(editor, window, CLIP, false) {
                editor.add_clip(&path);
            }
        }
        Request::Close => {
            if may_discard(editor, window) {
                editor.leave();
                window.close();
                return true;
            }
        }
    }
    window.request_redraw();
    false
}

fn open(editor: &mut Editor, window: &Window, path: PathBuf) {
    if is_sound(&path) {
        return editor.add_sound(&path);
    }
    if is_film(&path) {
        return editor.add_clip(&path);
    }
    if !is_project(&path) {
        return editor.import(&path);
    }
    if may_discard(editor, window) {
        match load_scene(&path) {
            Ok(scene) => {
                editor.message = format!("Abierto: {}", path.display());
                editor.note_file(&path);
                editor.replace(scene, Some(path));
            }
            Err(error) => editor.message = error,
        }
    }
}

/// Devuelve true si se ha guardado.
fn save(editor: &mut Editor, window: &Window, ask_path: bool) -> bool {
    editor.commit_code();
    let known = editor.path.clone().filter(|_| !ask_path);
    let Some(path) = known.or_else(|| choose(editor, window, PROJECT, true)) else { return false };
    match edilpir_scene::save(&editor.document.scene, &path) {
        Ok(()) => {
            editor.message = format!("Guardado: {}", path.display());
            editor.document.mark_saved();
            editor.note_file(&path);
            editor.path = Some(path);
            true
        }
        Err(error) => {
            editor.message = error;
            false
        }
    }
}

/// Pregunta antes de perder cambios.
fn may_discard(editor: &mut Editor, window: &Window) -> bool {
    editor.commit_code();
    if !editor.document.has_unsaved_changes() {
        return true;
    }
    match ask(editor, window, "Hay cambios sin guardar. ¿Quieres guardarlos?") {
        Answer::Yes => save(editor, window, false),
        Answer::No => true,
        Answer::Cancel => false,
    }
}

// Windows trae sus diálogos. En los demás sistemas cada escritorio tiene los suyos, así
// que se dibujan aquí.
#[cfg(windows)]
fn choose(_: &mut Editor, window: &Window, kind: FileKind, saving: bool) -> Option<PathBuf> {
    if saving { window.save_file(kind) } else { window.open_file(kind) }
}

#[cfg(windows)]
fn ask(_: &mut Editor, window: &Window, question: &str) -> Answer {
    window.ask(question)
}

#[cfg(not(windows))]
fn choose(editor: &mut Editor, window: &Window, kind: FileKind, saving: bool) -> Option<PathBuf> {
    let dialog = Chooser::new(kind, saving, editor.path.as_deref());
    converse(editor, window, dialog).flatten()
}

#[cfg(not(windows))]
fn ask(editor: &mut Editor, window: &Window, question: &str) -> Answer {
    converse(editor, window, Question::new(question)).unwrap_or(Answer::Cancel)
}

/// Atiende un diálogo hasta que se decide algo. `None` si se pierde la ventana.
#[cfg(not(windows))]
fn converse<D: Dialog>(editor: &mut Editor, window: &Window, mut dialog: D) -> Option<D::Result> {
    let mut host = Host::new(editor.frame(), window.size().0);
    let mut pressed = false;
    window.set_pointer(Default::default());
    window.request_redraw();
    loop {
        let event = window.next_event().ok()??;
        pressed |= matches!(event, Event::MouseDown { .. });
        if matches!(event, Event::MouseUp { .. }) && !pressed {
            // Suelta lo que se pulsó antes de abrir el diálogo: es del editor.
            editor.event(event);
            continue;
        }
        if let Some(result) = host.event(&mut dialog, &event) {
            return Some(result);
        }
        // Una pulsación se atiende en el acto; lo demás, cuando no quede nada por leer.
        if !matches!(event, Event::Redraw | Event::MouseDown { .. } | Event::MouseUp { .. }) {
            window.request_redraw();
            continue;
        }
        let (width, height) = window.size();
        if width == 0 || height == 0 {
            continue;
        }
        let (pixels, result) = host.draw(&mut dialog, (width, height), window.scale());
        window.present(pixels, width, height);
        if result.is_some() {
            return result;
        }
    }
}

/// Un juego exportado: sin editor, sin preferencias y sin copias.
fn play(package: Package) -> Result<(), String> {
    let mut editor = Editor::playing(package);
    let title = editor.title();
    run(&title, 1440, 900, move |window, event| handle(&mut editor, window, event))
}

fn main() -> Result<(), String> {
    if let Some(game) = carried() {
        return play(game?);
    }
    let mut editor = Editor::new(demo_scene());
    editor.remember();
    if let Some(path) = std::env::args_os().nth(1) {
        let path = Path::new(&path);
        match load_scene(path) {
            Ok(scene) => {
                if is_project(path) {
                    editor.note_file(path);
                }
                editor.replace(scene, is_project(path).then(|| path.into()));
            }
            Err(error) => editor.message = error,
        }
    }
    editor.greet(std::env::args_os().len() > 1);
    let mut connected = false;
    run("Edilpir", 1440, 900, move |window, event| {
        if !std::mem::replace(&mut connected, true) {
            editor.set_waker(Arc::new(window.waker()));
        }
        handle(&mut editor, window, event);
    })
}
