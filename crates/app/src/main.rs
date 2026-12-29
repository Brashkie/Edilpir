//! Editor: `edilpir [proyecto.edil | modelo.glb | modelo.gltf | modelo.obj]`
#![windows_subsystem = "windows"]

use edilpir::{Editor, Request, demo_scene, is_project, load_scene, new_scene, save_png};
use edilpir_platform::{Answer, Event, FileKind, Window, run};
use std::path::{Path, PathBuf};
use std::sync::Arc;

const PROJECT: FileKind = FileKind { name: "Proyecto de Edilpir", extensions: &["edil"] };
const OPENABLE: FileKind =
    FileKind { name: "Proyecto o modelo", extensions: &["edil", "glb", "gltf", "obj"] };
const MODEL: FileKind = FileKind { name: "Modelo glTF (.glb) u OBJ", extensions: &["glb", "obj"] };
const PNG: FileKind = FileKind { name: "Imagen PNG", extensions: &["png"] };
const SEQUENCE: FileKind = FileKind { name: "Secuencia de imágenes PNG", extensions: &["png"] };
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
        Request::Open => {
            if let Some(path) = window.open_file(OPENABLE) {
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
            if let Some(path) = window.save_file(PNG) {
                editor.message = match save_png(&path, editor.view()) {
                    Ok(()) => format!("Imagen guardada: {}", path.display()),
                    Err(error) => error,
                };
            }
        }
        Request::ExportModel => {
            if let Some(path) = window.save_file(MODEL) {
                editor.message = match editor.document.scene.flattened().and_then(|s| edilpir_exchange::export(&s, &path)) {
                    Ok(()) => format!("Modelo guardado: {}", path.display()),
                    Err(error) => error,
                };
            }
        }
        Request::ExportSequence => {
            if let Some(path) = window.save_file(SEQUENCE) {
                editor.export_sequence(&path);
            }
        }
        Request::OpenTexture(slot) => {
            if let Some(path) = window.open_file(IMAGE) {
                editor.set_texture(&path, slot);
            }
        }
        Request::Close => {
            if may_discard(editor, window) {
                window.close();
                return true;
            }
        }
    }
    window.request_redraw();
    false
}

fn open(editor: &mut Editor, window: &Window, path: PathBuf) {
    if !is_project(&path) {
        return editor.import(&path);
    }
    if may_discard(editor, window) {
        match load_scene(&path) {
            Ok(scene) => {
                editor.message = format!("Abierto: {}", path.display());
                editor.replace(scene, Some(path));
            }
            Err(error) => editor.message = error,
        }
    }
}

/// Devuelve true si se ha guardado.
fn save(editor: &mut Editor, window: &Window, ask_path: bool) -> bool {
    let known = editor.path.clone().filter(|_| !ask_path);
    let Some(path) = known.or_else(|| window.save_file(PROJECT)) else { return false };
    match edilpir_scene::save(&editor.document.scene, &path) {
        Ok(()) => {
            editor.message = format!("Guardado: {}", path.display());
            editor.document.mark_saved();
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
    if !editor.document.has_unsaved_changes() {
        return true;
    }
    match window.ask("Hay cambios sin guardar. ¿Quieres guardarlos?") {
        Answer::Yes => save(editor, window, false),
        Answer::No => true,
        Answer::Cancel => false,
    }
}

fn main() -> Result<(), String> {
    let mut editor = Editor::new(demo_scene());
    if let Some(path) = std::env::args_os().nth(1) {
        let path = Path::new(&path);
        match load_scene(path) {
            Ok(scene) => editor.replace(scene, is_project(path).then(|| path.into())),
            Err(error) => editor.message = error,
        }
    }
    let mut connected = false;
    run("Edilpir", 1440, 900, move |window, event| {
        if !std::mem::replace(&mut connected, true) {
            editor.set_waker(Arc::new(window.waker()));
        }
        handle(&mut editor, window, event);
    })
}
