//! Entrada segura al reparto entre hilos del núcleo (`native/tasks.zig`).

use std::any::Any;
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::sync::{Mutex, PoisonError};

#[repr(C)]
pub(crate) struct Raw {
    _private: [u8; 0],
}

unsafe extern "C" {
    fn edilpir_pool_open(threads: usize) -> *mut Raw;
    fn edilpir_pool_close(pool: *mut Raw);
    fn edilpir_pool_threads(pool: *const Raw) -> usize;
    fn edilpir_pool_run(
        pool: *mut Raw,
        count: usize,
        context: *const c_void,
        task: extern "C" fn(*const c_void, usize),
    );
}

/// Hilos que duermen cuando no hay trabajo.
pub struct Pool(*mut Raw);

// SAFETY: el núcleo admite encargos desde varios hilos a la vez.
unsafe impl Send for Pool {}
unsafe impl Sync for Pool {}

/// Lo que se le pasa al núcleo: la función y el primer pánico que haya.
struct Call<'a> {
    task: &'a (dyn Fn(usize) + Sync),
    panic: Mutex<Option<Box<dyn Any + Send>>>,
}

extern "C" fn call(context: *const c_void, index: usize) {
    // SAFETY: es el `Call` de `run`, que no vuelve hasta que acaban todas las tareas.
    let call = unsafe { &*context.cast::<Call>() };
    // Un pánico no puede atravesar el núcleo: se guarda y sigue en quien encargó.
    if let Err(payload) = catch_unwind(AssertUnwindSafe(|| (call.task)(index))) {
        call.panic.lock().unwrap_or_else(PoisonError::into_inner).get_or_insert(payload);
    }
}

impl Pool {
    /// `threads` incluye al hilo que llama; con 1 no se crea ningún hilo.
    pub fn new(threads: usize) -> Pool {
        // SAFETY: sin memoria no vuelve.
        Pool(unsafe { edilpir_pool_open(threads) })
    }

    pub fn with_all_cores() -> Pool {
        Pool::new(std::thread::available_parallelism().map_or(1, |n| n.get()))
    }

    pub fn threads(&self) -> usize {
        // SAFETY: está abierto.
        unsafe { edilpir_pool_threads(self.0) }
    }

    pub(crate) fn raw(&self) -> *mut Raw {
        self.0
    }

    /// Ejecuta `task(0..count)` en paralelo. Propaga el primer pánico.
    pub fn run(&self, count: usize, task: &(dyn Fn(usize) + Sync)) {
        let own = Call { task, panic: Mutex::new(None) };
        // SAFETY: `own` vive hasta que acaban todas las tareas.
        unsafe { edilpir_pool_run(self.0, count, (&raw const own).cast(), call) };
        if let Some(payload) = own.panic.into_inner().unwrap_or_else(PoisonError::into_inner) {
            resume_unwind(payload);
        }
    }

    /// Como `run`, dando a cada tarea acceso exclusivo a un elemento.
    pub fn for_each_mut<T: Send>(&self, items: &mut [T], task: impl Fn(usize, &mut T) + Sync) {
        struct Base<T>(*mut T);
        // SAFETY: cada índice se entrega una sola vez, sin alias.
        unsafe impl<T: Send> Sync for Base<T> {}
        impl<T> Base<T> {
            fn at(&self, i: usize) -> *mut T {
                self.0.wrapping_add(i)
            }
        }
        let base = Base(items.as_mut_ptr());
        // SAFETY: `i < items.len()` y cada `i` se ejecuta exactamente una vez.
        self.run(items.len(), &|i| task(i, unsafe { &mut *base.at(i) }));
    }
}

impl Drop for Pool {
    fn drop(&mut self) {
        // SAFETY: se cierra una vez, y nadie puede estar usándolo.
        unsafe { edilpir_pool_close(self.0) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn runs_every_index_once() {
        let pool = Pool::new(8);
        for _ in 0..500 {
            let mut hits = vec![0u32; 257];
            pool.for_each_mut(&mut hits, |i, h| *h += i as u32 + 1);
            assert!(hits.iter().enumerate().all(|(i, &h)| h == i as u32 + 1));
        }
    }

    #[test]
    fn panic_propagates_and_pool_survives() {
        let pool = Pool::new(4);
        let result = catch_unwind(AssertUnwindSafe(|| {
            pool.run(100, &|i| assert_ne!(i, 42));
        }));
        assert!(result.is_err());
        let sum = AtomicUsize::new(0);
        pool.run(10, &|i| {
            sum.fetch_add(i, Ordering::Relaxed);
        });
        assert_eq!(sum.into_inner(), 45);
    }

    #[test]
    fn nested_run_does_not_deadlock() {
        let pool = Pool::new(4);
        let sum = AtomicUsize::new(0);
        pool.run(8, &|_| {
            pool.run(8, &|_| {
                sum.fetch_add(1, Ordering::Relaxed);
            })
        });
        assert_eq!(sum.into_inner(), 64);
    }
}
