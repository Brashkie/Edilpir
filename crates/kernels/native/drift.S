/* Un paso de 64 partículas con AVX2 y FMA: el aire que gira, la velocidad y el suelo.
 *
 * Hace lo mismo que `step` en `drift.zig`, que explica las fórmulas. Va en dos vueltas:
 * primero los senos y cosenos, y luego lo demás. En una sola, cada resultado espera tanto
 * al anterior que la mitad del procesador se queda parada.
 *
 * Argumentos: `Drift` y `Table`, los dos de `drift.zig`. */

#ifdef __APPLE__
#define NAME(x) _##x
#else
#define NAME(x) x
#endif

#ifdef _WIN32
#define D rcx
#define T rdx
#else
#define D rdi
#define T rsi
#endif
#define I rax

/* Dónde está cada lista de 64 en `Drift`. */
#define PLACE_X 0
#define PLACE_Y 256
#define PLACE_Z 512
#define SPEED_X 768
#define SPEED_Y 1024
#define SPEED_Z 1280
#define HALF    1536
#define TIME    1792
#define LEFT    2048
#define SIN_X   2304
#define COS_X   2560
#define SIN_Y   2816
#define COS_Y   3072
#define SIN_Z   3328
#define COS_Z   3584
#define PUSH    3840
#define SWIRL   3852
#define DRAG    3856
#define BOUNCE  3860
#define STEP    3864
#define FLOOR   3868

.intel_syntax noprefix
.text

/* Si el procesador tiene AVX2 y FMA y el sistema guarda sus registros. */
.globl NAME(edilpir_drift_ready)
.p2align 4
NAME(edilpir_drift_ready):
    mov r9, rbx                 /* cpuid lo pisa y hay que conservarlo */
    xor r8d, r8d
    xor eax, eax
    cpuid
    cmp eax, 7
    jb 1f
    mov eax, 1
    xor ecx, ecx
    cpuid
    and ecx, 0x18001000         /* FMA, OSXSAVE y AVX */
    cmp ecx, 0x18001000
    jne 1f
    xor ecx, ecx
    xgetbv
    and eax, 6
    cmp eax, 6
    jne 1f
    mov eax, 7
    xor ecx, ecx
    cpuid
    shr ebx, 5                  /* AVX2 */
    and ebx, 1
    mov r8d, ebx
1:  mov eax, r8d
    mov rbx, r9
    ret

/* Seno y coseno de lo que marca una coordenada y el tiempo, en vueltas. */
.macro wave place, rate, out
    vmovups ymm0, [D + I + TIME]
    vmulps ymm0, ymm0, [T + \rate]
    vfmadd231ps ymm0, ymm15, [D + I + \place]
    vroundps ymm1, ymm0, 8
    vsubps ymm0, ymm0, ymm1
    vmulps ymm1, ymm0, ymm0
    vmovaps ymm2, ymm14
    vmovaps ymm3, ymm10
    vfmadd213ps ymm2, ymm1, ymm13
    vfmadd213ps ymm3, ymm1, ymm9
    vfmadd213ps ymm2, ymm1, ymm12
    vfmadd213ps ymm3, ymm1, ymm8
    vfmadd213ps ymm2, ymm1, ymm11
    vfmadd213ps ymm3, ymm1, ymm7
    vmulps ymm2, ymm2, ymm0
    vmulps ymm3, ymm3, ymm2
    vmovaps ymm0, ymm6
    vfnmadd231ps ymm0, ymm2, ymm2
    vmovups [D + I + \out], ymm3
    vmovups [D + I + \out + 256], ymm0
.endm

.globl NAME(edilpir_drift)
.p2align 4
NAME(edilpir_drift):
#ifdef _WIN32
    sub rsp, 168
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
#endif
    vmovaps ymm6, [T + 288]             /* unos */
    vxorps xmm0, xmm0, xmm0
    vucomiss xmm0, [D + SWIRL]
    je 2f                               /* sin remolino no hacen falta */

    vmovaps ymm15, [T]                  /* vueltas por metro */
    vmovaps ymm14, [T + 32]
    vmovaps ymm13, [T + 64]
    vmovaps ymm12, [T + 96]
    vmovaps ymm11, [T + 128]
    vmovaps ymm10, [T + 160]
    vmovaps ymm9, [T + 192]
    vmovaps ymm8, [T + 224]
    vmovaps ymm7, [T + 256]
    xor eax, eax
    .p2align 4
1:  wave PLACE_X, 320, SIN_X
    wave PLACE_Y, 352, SIN_Y
    wave PLACE_Z, 384, SIN_Z
    add I, 32
    cmp eax, 256
    jb 1b

2:  vbroadcastss ymm15, [D + SWIRL]
    vbroadcastss ymm14, [D + PUSH]
    vbroadcastss ymm13, [D + PUSH + 4]
    vbroadcastss ymm12, [D + PUSH + 8]
    vbroadcastss ymm11, [D + STEP]
    vbroadcastss ymm10, [D + DRAG]
    vbroadcastss ymm9, [D + BOUNCE]
    xor eax, eax
    .p2align 4
3:  vmovups ymm0, [D + I + LEFT]
    vminps ymm8, ymm0, ymm11            /* lo que dura el paso de cada una */
    vsubps ymm0, ymm0, ymm8
    vaddps ymm1, ymm8, [D + I + TIME]
    vmovups [D + I + LEFT], ymm0
    vmovups [D + I + TIME], ymm1
    vmovaps ymm7, ymm6
    vfmadd231ps ymm7, ymm10, ymm8
    vdivps ymm7, ymm6, ymm7             /* lo que deja el aire de la velocidad */

    vmovups ymm0, [D + I + SIN_X]
    vmovups ymm1, [D + I + SIN_Y]
    vmovups ymm2, [D + I + SIN_Z]
    vaddps ymm3, ymm2, [D + I + COS_Y]
    vaddps ymm4, ymm0, [D + I + COS_Z]
    vaddps ymm5, ymm1, [D + I + COS_X]
    vfmadd231ps ymm3, ymm1, [D + I + COS_Y]
    vfmadd231ps ymm4, ymm2, [D + I + COS_Z]
    vfmadd231ps ymm5, ymm0, [D + I + COS_X]
    vfnmadd231ps ymm3, ymm2, ymm2
    vfnmadd231ps ymm4, ymm0, ymm0
    vfnmadd231ps ymm5, ymm1, ymm1

    vfmadd213ps ymm3, ymm15, ymm14
    vfmadd213ps ymm4, ymm15, ymm13
    vfmadd213ps ymm5, ymm15, ymm12
    vfmadd213ps ymm3, ymm8, [D + I + SPEED_X]
    vfmadd213ps ymm4, ymm8, [D + I + SPEED_Y]
    vfmadd213ps ymm5, ymm8, [D + I + SPEED_Z]
    vmulps ymm3, ymm3, ymm7
    vmulps ymm4, ymm4, ymm7
    vmulps ymm5, ymm5, ymm7
    vmovups ymm0, [D + I + PLACE_X]
    vmovups ymm1, [D + I + PLACE_Y]
    vmovups ymm2, [D + I + PLACE_Z]
    vfmadd231ps ymm0, ymm3, ymm8
    vmovaps ymm7, ymm1
    vfmadd231ps ymm2, ymm5, ymm8
    vfmadd231ps ymm1, ymm4, ymm8
    vmovups [D + I + PLACE_X], ymm0
    vmovups [D + I + PLACE_Z], ymm2

    /* El suelo: estaba encima, ahora no, y baja. */
    vmovups ymm0, [D + I + HALF]
    vaddps ymm7, ymm7, ymm0
    vxorps ymm2, ymm2, ymm2
    vcmpps ymm7, ymm2, ymm7, 1
    vcmpps ymm8, ymm2, ymm8, 1
    vandps ymm7, ymm7, ymm8
    vbroadcastss ymm8, [D + FLOOR]
    vandps ymm7, ymm7, ymm8
    vcmpps ymm8, ymm1, ymm0, 1
    vandps ymm7, ymm7, ymm8
    vandps ymm7, ymm7, ymm4             /* queda el signo de la velocidad */
    vblendvps ymm1, ymm1, ymm0, ymm7
    vmovups [D + I + PLACE_Y], ymm1
    vmulps ymm0, ymm4, ymm9
    vcmpps ymm1, ymm0, [T + 416], 1     /* si no llega a esto, se para */
    vandps ymm0, ymm0, ymm1
    vsubps ymm0, ymm2, ymm0
    vblendvps ymm4, ymm4, ymm0, ymm7
    vmovups [D + I + SPEED_Y], ymm4
    vblendvps ymm0, ymm6, [T + 448], ymm7
    vmulps ymm3, ymm3, ymm0
    vmulps ymm5, ymm5, ymm0
    vmovups [D + I + SPEED_X], ymm3
    vmovups [D + I + SPEED_Z], ymm5
    add I, 32
    cmp eax, 256
    jb 3b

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
    add rsp, 168
#endif
    ret

#if defined(__linux__)
.section .note.GNU-stack,"",@progbits
#endif
