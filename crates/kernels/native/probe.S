// Toca una a una las páginas de pila que va a usar una función con muchos datos locales. Así,
// si no cabe, choca con la página de guarda y el programa se detiene en vez de pisar otra
// memoria. Zig la llama al entrar en esas funciones y solo la trae cuando enlaza él; aquí
// enlaza Rust. En Windows no hace falta: la pone el sistema.
//
// Recibe en rax lo que ocupará la función. No cambia ningún registro.

        .text
        .globl  __zig_probe_stack
#ifdef __ELF__
        .hidden __zig_probe_stack
        .type   __zig_probe_stack, @function
#endif
        .p2align 4
__zig_probe_stack:
        pushq   %rcx
        movq    %rax, %rcx
        cmpq    $4096, %rcx
        jb      2f
1:      subq    $4096, %rsp
        orl     $0, 16(%rsp)
        subq    $4096, %rcx
        cmpq    $4096, %rcx
        ja      1b
2:      subq    %rcx, %rsp
        orl     $0, 16(%rsp)
        addq    %rax, %rsp
        popq    %rcx
        ret

#ifdef __ELF__
        .size   __zig_probe_stack, . - __zig_probe_stack
        .section .note.GNU-stack, "", @progbits
#endif
