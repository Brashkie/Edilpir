// En cada imagen: el objeto llega en ecx y los segundos en xmm1. En Linux, en edi y xmm0.
// Lo que se llama desde aquí recibe sus valores igual, por orden.
.intel_syntax noprefix
.text
.globl al_actualizar
al_actualizar:
    sub rsp, 40
    // girar(yo, 0, 90 * segundos, 0)
#ifdef _WIN32
    movaps xmm2, xmm1
    mulss xmm2, dword ptr [rip + grados]
    xorps xmm1, xmm1
    xorps xmm3, xmm3
#else
    movaps xmm1, xmm0
    mulss xmm1, dword ptr [rip + grados]
    xorps xmm0, xmm0
    xorps xmm2, xmm2
#endif
    call girar
    add rsp, 40
    ret

.data
grados: .float 90.0
