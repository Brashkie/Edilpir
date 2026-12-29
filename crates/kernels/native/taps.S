/* Suma de los vecinos del filtro que quita el ruido, con AVX2 y FMA.
 *
 * Es el trozo de `image.c` en el que se va casi todo el tiempo: 25 vecinos por píxel y
 * pasada. Aquí se recorre al revés que en C: se queda en 8 píxeles hasta acabar con todos
 * sus vecinos, de modo que las cuatro sumas no salen de los registros. Los dieciséis
 * registros están ocupados: lo del centro, las sumas y tres de paso.
 *
 *   peso = base * (máx(0, n·n')^4 * máx(0, 1 - |z - z'| * a - |l - l'| * b))^8
 *
 * El argumento es un `Taps` de `image.c`. */

#ifdef __APPLE__
#define NAME(x) _##x
#else
#define NAME(x) x
#endif

#define JOB    r10
#define LIGHT  r8
#define GUIDE  r9
#define CENTER r11
#define SUMS   rdx
#define X      rax
#define TAP    rsi
#define LEFT   edi
#define Q      rcx

/* Bytes de un plano al siguiente: `STRIDE` de `image.c`. */
#define NEXT 1344

#define RED   ymm0
#define GREEN ymm1
#define BLUE  ymm2
#define TOTAL ymm3
#define W     ymm4
#define FADE  ymm5
#define GAP   ymm6
#define ONE   ymm7
#define NX    ymm8
#define NY    ymm9
#define NZ    ymm10
#define DEPTH ymm11
#define PER_DEPTH ymm12
#define MEAN  ymm13
#define PER_LUMA  ymm14
#define ZERO  ymm15

.intel_syntax noprefix
.text

.globl NAME(edilpir_taps)
.p2align 4
NAME(edilpir_taps):
#ifdef _WIN32
    push rsi
    push rdi
    sub rsp, 160
    vmovups [rsp], xmm6
    vmovups [rsp + 16], xmm7
    vmovups [rsp + 32], xmm8
    vmovups [rsp + 48], xmm9
    vmovups [rsp + 64], xmm10
    vmovups [rsp + 80], xmm11
    vmovups [rsp + 96], xmm12
    vmovups [rsp + 112], xmm13
    vmovups [rsp + 128], xmm14
    vmovups [rsp + 144], xmm15
    mov JOB, rcx
#else
    mov JOB, rdi
#endif
    mov LIGHT, [JOB]
    mov CENTER, [JOB + 8]
    mov SUMS, [JOB + 16]
    lea GUIDE, [LIGHT + NEXT * 4]
    vbroadcastss ONE, [rip + unit]
    vxorps ZERO, ZERO, ZERO
    xor eax, eax

    .p2align 4
1:  vmovups NX, [GUIDE + X]
    vmovups NY, [GUIDE + X + NEXT]
    vmovups NZ, [GUIDE + X + NEXT * 2]
    vmovups DEPTH, [GUIDE + X + NEXT * 3]
    vmovups MEAN, [CENTER + X]
    vmovups PER_LUMA, [CENTER + X + 1024]
    vmovups PER_DEPTH, [CENTER + X + 2048]
    vxorps RED, RED, RED
    vxorps GREEN, GREEN, GREEN
    vxorps BLUE, BLUE, BLUE
    vxorps TOTAL, TOTAL, TOTAL
    mov TAP, [JOB + 24]
    mov LEFT, 25

    .p2align 4
2:  mov Q, [TAP]
    lea Q, [X + Q * 4]
    vmulps W, NX, [GUIDE + Q]
    vmovaps FADE, ONE
    vsubps GAP, DEPTH, [GUIDE + Q + NEXT * 3]
    vfmadd231ps W, NY, [GUIDE + Q + NEXT]
    vandps GAP, GAP, [rip + positive]
    vfnmadd231ps FADE, GAP, PER_DEPTH
    vsubps GAP, MEAN, [LIGHT + Q + NEXT * 3]
    vfmadd231ps W, NZ, [GUIDE + Q + NEXT * 2]
    vandps GAP, GAP, [rip + positive]
    vfnmadd231ps FADE, GAP, PER_LUMA
    /* Con un valor no numérico, `vmaxps` se queda con el segundo: cero. */
    vmaxps W, W, ZERO
    vmulps W, W, W
    vmaxps FADE, FADE, ZERO
    vmulps W, W, W
    vmulps W, W, FADE
    vbroadcastss GAP, [TAP + 8]
    vmulps W, W, W
    vmulps W, W, W
    vmulps W, W, W
    vmulps W, W, GAP
    vfmadd231ps RED, W, [LIGHT + Q]
    vfmadd231ps GREEN, W, [LIGHT + Q + NEXT]
    vfmadd231ps BLUE, W, [LIGHT + Q + NEXT * 2]
    vaddps TOTAL, TOTAL, W
    add TAP, 16
    dec LEFT
    jnz 2b

    vmovups [SUMS + X], RED
    vmovups [SUMS + X + 1024], GREEN
    vmovups [SUMS + X + 2048], BLUE
    vmovups [SUMS + X + 3072], TOTAL
    add X, 32
    mov Q, [JOB + 32]
    shl Q, 2
    cmp X, Q
    jb 1b

    vzeroupper
#ifdef _WIN32
    vmovups xmm6, [rsp]
    vmovups xmm7, [rsp + 16]
    vmovups xmm8, [rsp + 32]
    vmovups xmm9, [rsp + 48]
    vmovups xmm10, [rsp + 64]
    vmovups xmm11, [rsp + 80]
    vmovups xmm12, [rsp + 96]
    vmovups xmm13, [rsp + 112]
    vmovups xmm14, [rsp + 128]
    vmovups xmm15, [rsp + 144]
    add rsp, 160
    pop rdi
    pop rsi
#endif
    ret

#if defined(_WIN32)
.section .rdata,"dr"
#elif defined(__APPLE__)
.section __TEXT,__const
#else
.section .rodata
#endif
.p2align 5
positive: .fill 8, 4, 0x7fffffff
unit:     .float 1.0

#if defined(__linux__)
.section .note.GNU-stack,"",@progbits
#endif
